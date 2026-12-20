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
    init(research:Bool=false){agent=research ? "research":"desktop-guide"}
    private var process: Process?
    private let lock = NSLock()
    private var input:FileHandle!
    private var output:FileHandle!
    private var pending=Data()
    private var counter=0
    private var session=""
    private var root:URL?
    private var closed=false
    private var activeCancelToken:Int=0
    private var inFlight=false
    func close() {
        lock.lock()
        closed=true
        activeCancelToken+=1
        let p=process
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
        queue.async { [self] in
            try? input?.close()
            if let root { try? FileManager.default.removeItem(at:root) }
        }
    }
    /// Immediately cancels an in-flight ACP prompt via `session/cancel` notification.
    func cancelCurrentTurn() {
        lock.lock()
        activeCancelToken+=1
        let sid=session
        let handle=input
        let running=inFlight && !closed
        lock.unlock()
        guard running,!sid.isEmpty,let handle else {return}
        if var data=try? JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","method":"session/cancel","params":["sessionId":sid]]) {
            data.append(10)
            try? handle.write(contentsOf:data)
        }
    }
    var isBusy:Bool {
        lock.lock()
        defer {lock.unlock()}
        return inFlight
    }
    private func send(_ obj:Obj) throws {
        var data=try JSONSerialization.data(withJSONObject:obj)
        data.append(10)
        lock.lock()
        let handle=input
        lock.unlock()
        try handle?.write(contentsOf:data)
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
            if poll(&fd,1,80) <= 0 {continue}
            let data=output.availableData
            guard !data.isEmpty else {throw Problem("AGY 已断开，请检查 agy 登录状态")}
            pending.append(data)
            if pending.count>4_000_000 {throw Problem("ACP 消息过大")}
        }
        throw Problem("AGY 响应超时，请检查网络或配额")
    }
    private func rpc(_ method:String,_ params:Obj,cancelToken:Int?=nil,chunk:((String)->Void)?=nil) throws -> Obj {
        counter+=1
        try send(["jsonrpc":"2.0","id":counter,"method":method,"params":params])
        let deadline=now()+(agent=="research" ? 55:35)
        while true {
            let m=try line(deadline,cancelToken:cancelToken)
            if let name=m["method"] as? String {
                if let id=m["id"] {
                    try send(["jsonrpc":"2.0","id":id,"error":["code":-32601,"message":"Client capability unavailable"]])
                } else if name=="session/update", let arg=m["params"] as? Obj, arg["sessionId"] as? String == session,
                          let up=arg["update"] as? Obj {
                    if up["sessionUpdate"] as? String == "agent_message_chunk",
                          let part=up["content"] as? Obj, let text=part["text"] as? String {chunk?(text)}
                }
                continue
            }
            guard m["id"] as? Int == counter else {continue}
            if let error=m["error"] as? Obj {
                let reason=(error["message"] as? String ?? "").lowercased()
                if reason.contains("cancel") {throw CancellationError()}
                if reason.contains("auth") {throw Problem("请在终端登录 agy 后重试")}
                if reason.contains("quota") {throw Problem("AGY 配额不足")}
                throw Problem("AGY 调用失败（\(method)），请重连")
            }
            return m["result"] as? Obj ?? [:]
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
                input=sendPipe.fileHandleForWriting; output=recvPipe.fileHandleForReading
                lock.lock()
                if closed {lock.unlock();return}
                do {try p.run();process=p;lock.unlock()} catch {lock.unlock();throw error}
                _=try rpc("initialize",["protocolVersion":1,"clientCapabilities":Obj(),"clientInfo":["name":"Groudig","version":"0.1"]])
                let info=try rpc("session/new",["cwd":dir.path,"mcpServers":[]])
                guard let sid=info["sessionId"] as? String else {throw Problem("AGY 会话创建失败")}
                session=sid
                for (id,val) in [("model","gemini-helium"),("thought_level","low")] {
                    let result=try rpc("session/set_config_option",["sessionId":sid,"configId":id,"value":val])
                    guard let opts=result["configOptions"] as? [Obj], opts.contains(where:{$0["id"] as? String==id && $0["currentValue"] as? String==val}) else {throw Problem("无法确认 Helium Low 选择")}
                }
                DispatchQueue.main.async{callback(.success(()))}
            } catch {DispatchQueue.main.async{callback(.failure(error))}}
        }
    }
    func webPrompt(_ data:Obj) async throws ->Obj {
        let body=try JSONSerialization.data(withJSONObject:data)
        return try await withCheckedThrowingContinuation { continuation in
            let work=DispatchWorkItem { [self] in
                do {
                    guard agent=="research" else {throw Problem("检索会话无效")}
                    var text=""
                    let response=try rpc("session/prompt",["sessionId":session,"prompt":[["type":"text","text":String(decoding:body,as:UTF8.self)]]]){text+=$0}
                    guard response["stopReason"] as? String=="end_turn",
                          let begin=text.firstIndex(of:"{"),let end=text.lastIndex(of:"}"),begin<end,
                          let value=try JSONSerialization.jsonObject(with:Data(text[begin...end].utf8)) as? Obj
                    else {throw Problem("没有收到有效的阅读结果")}
                    continuation.resume(returning:value)
                } catch {continuation.resume(throwing:error)}
            }
            queue.async(execute:work)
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
        queue.async { [self] in
            do {
                let body=try JSONSerialization.data(withJSONObject:["语音转写":transcript,"已打开":done.map(\.rawValue)] as Obj)
                let start=now()
                var first:Double?,text=""
                let response=try rpc("session/prompt",["sessionId":session,"prompt":[["type":"text","text":String(decoding:body,as:UTF8.self)]]]){ part in
                    if first==nil && !part.isEmpty {first=now()-start}
                    text+=part
                }
                guard response["stopReason"] as? String=="end_turn" else {throw Problem("He 未完成规划")}
                let plan=Plan(apps:try Self.parse(text),first:first,elapsed:now()-start)
                DispatchQueue.main.async {callback(.success(plan))}
            } catch {DispatchQueue.main.async{callback(.failure(error))}}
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

    // Accept only an answer envelope. Never expose a partial action or JSON syntax.
    static func answerPrefix(_ raw: String) -> String? {
        guard raw.utf8.count <= 8192,
              let start = raw.range(of: #"^\s*(?:```(?:json)?\s*)?\{\s*"action"\s*:\s*"answer"\s*,\s*"reply"\s*:\s*""#, options: .regularExpression) else { return nil }
        var escaped = false
        var value = "\""
        for c in raw[start.upperBound...] {
            if c == "\"" && !escaped { break }
            value.append(c)
            escaped = c == "\\" && !escaped
        }
        guard let result = try? JSONDecoder().decode(String.self, from: Data((value + "\"").utf8)),
              !result.isEmpty, result.count <= 600 else { return nil }
        return result
    }

    private static func extractJSON(_ raw: String) -> Data? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}") {
            return Data(trimmed.utf8)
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
        audioHint: String? = nil,
        lastReplyAge: Int? = nil,
        lastReply: String? = nil,
        steering: Obj? = nil,
        desktop: Bool = true,
        pendingQuestion: String? = nil,
        preview: Bool = false,
        alternative: String? = nil,
        progress: [String] = [],
        onReply: (@MainActor (String) -> Void)? = nil
    ) async throws -> Outcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let work = DispatchWorkItem { [self] in
                    self.lock.lock()
                    let token = self.activeCancelToken
                    self.inFlight = true
                    self.lock.unlock()
                    defer {
                        self.lock.lock()
                        self.inFlight = false
                        self.lock.unlock()
                    }
                    do {
                        if Task.isCancelled { throw CancellationError() }
                        var request: Obj = [desktop ? "desktop" : "vision": task, "points": points]
                        if !controls.isEmpty { request["controls"] = controls }
                        if image != nil,let priorControl,controls.indices.contains(priorControl) {
                            request["priorControl"] = priorControl
                        }
                        if let context, !context.isEmpty { request["context"] = context }
                        if let memory, !memory.isEmpty { request["memory"] = memory }
                        if let desktopContext, !desktopContext.isEmpty { request["desktopContext"] = desktopContext }
                        if let audioHint, !audioHint.isEmpty { request["audioHint"] = audioHint }
                        if let lastReplyAge { request["lastReplyAgeSec"] = lastReplyAge }
                        if let lastReply, !lastReply.isEmpty { request["lastReply"] = lastReply }
                        if let steering { request["steering"] = steering }
                        if let alternative { request["alternative"] = alternative }
                        if !progress.isEmpty { request["progress"] = progress }
                        if preview { request["preview"] = true }
                        if let pendingQuestion { request["pendingQuestion"] = pendingQuestion }
                        let body = try JSONSerialization.data(withJSONObject: request)
                        var items = [Obj]()
                        if let image {
                            items.append(["type": "image", "data": image.base64EncodedString(), "mimeType": mimeType])
                        }
                        items.append(["type": "text", "text": String(decoding: body, as: UTF8.self)])
                        var text = ""
                        let reply = try rpc("session/prompt", ["sessionId": session, "prompt": items], cancelToken: token) { chunk in
                            text += chunk
                            if let onReply, let value = Self.answerPrefix(text) {
                                DispatchQueue.main.async { onReply(value) }
                            }
                        }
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
                    }
                    struct Timing: Decodable { let seconds: Double }
                    guard reply["stopReason"] as? String == "end_turn",
                          let jsonData = Self.extractJSON(text),
                          let answer = try? JSONDecoder().decode(Answer.self, from: jsonData) else {
                        throw Problem("He 未返回有效操作")
                    }
                    let timing = try? JSONDecoder().decode(Timing.self, from: jsonData)
                    let seconds = timing.map { answer.action == "answer" && $0.seconds == 0 ? 0 : min(180, max(2, $0.seconds)) }
                    struct Verification: Decodable {let verified: Bool}
                    let verified = answer.action == "answer" && image != nil && !progress.isEmpty &&
                        (try? JSONDecoder().decode(Verification.self, from:jsonData))?.verified == true
                    func finish(_ decision: Decision) {
                        continuation.resume(returning: (decision, seconds, answer.answered == true, verified))
                    }
                    switch desktop ? answer.action : "click" {
                    case "answer":
                        guard let msg = answer.reply?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !msg.isEmpty, msg.count <= 600 else { throw Problem("未收到有效回答") }
                        finish(.answer(msg))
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
                        finish(.type(text: String(content.prefix(500)), id: validID, x: vx, y: vy, clear: answer.clear == true, submit: answer.submit == true, label: answer.label))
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
                } catch { continuation.resume(throwing: error) }
                }
                queue.async(execute: work)
            }
        } onCancel: {
            self.cancelCurrentTurn()
        }
    }
}
