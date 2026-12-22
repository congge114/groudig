import AVFoundation
import Foundation

enum Target:String,CaseIterable {
    case calculator,calendar,notes,clock,safari,textedit,maps
    var spec:(String,String,String) {
        switch self {
        case .calculator:return ("计算器","com.apple.calculator","plus.forwardslash.minus")
        case .calendar:return ("日历","com.apple.iCal","calendar")
        case .notes:return ("备忘录","com.apple.Notes","note.text")
        case .clock:return ("时钟","com.apple.clock","clock")
        case .safari:return ("浏览器","com.apple.Safari","safari")
        case .textedit:return ("文本编辑","com.apple.TextEdit","doc.text")
        case .maps:return ("地图","com.apple.Maps","map")
        }
    }
    var title:String {spec.0}
    static func blocked(_ s:String)->Bool {
        Session.hasCorrection(s) || ["先等","之前","以前","关闭","先问","等等","无需"].contains(where:s.contains)
    }
    static func leading(_ s:String)->Target? {
        if blocked(s) {return nil}
        let prefixes=["","帮我","请","请帮我","我","给我","先","麻烦","请先","帮我先"]
        for a in allCases {
            for verb in ["打开","启动","开启"] where prefixes.contains(where:{s.hasPrefix($0+verb+a.title)}) {return a}
        }
        return nil
    }
    static func mentioned(_ s:String)->[Target] {
        allCases.filter{s.contains($0.title)}.sorted{s.range(of:$0.title)!.lowerBound<s.range(of:$1.title)!.lowerBound}
    }
}
final class SpeechModel {
    let model:OpaquePointer
    init() throws {
        vosk_set_log_level(-1)
        guard let path=Bundle.main.resourceURL?.appendingPathComponent("model").path,
              let m=vosk_model_new(path) else {throw Problem("无法加载离线中文模型")}
        model=m
    }
    deinit {vosk_model_free(model)}
}
enum ListeningRange:String,CaseIterable {
    case sensitive="较远",normal="近距离",strict="仅近处大声"
    var floor:Double {
        switch self {case .sensitive:return 0.005;case .normal:return 0.012;case .strict:return 0.025}
    }
}
// The main thread may authorize one short pause for this decoder. Any new
// voiced frame or ASR revision invalidates the authorization automatically.
final class EndpointHint: @unchecked Sendable {
    private let lock=NSLock()
    private var approved:(String,Double)?
    func allow(_ text:String, through end:Double) {
        lock.lock();defer {lock.unlock()}
        approved=(text,end)
    }
    func revoke() {
        lock.lock();defer {lock.unlock()}
        approved=nil
    }
    func matches(_ text:String, end:Double?) -> Bool {
        lock.lock();defer {lock.unlock()}
        guard let approved else {return false}
        return approved.0==text && approved.1==end
    }
}
struct Sample {
    let endpoint=EndpointHint()
    var stableFor=0.0
    var silence=0.0
    var shortEndpoint=false
    // Duration above each threshold before the recognizer applies gain.
    var audible=[ListeningRange:Double]()
    var speechTime=0.0
    var peakRMS=0.0
    var noiseFloor=0.00045
    var snr:Double {peakRMS/max(0.0004,noiseFloor)}
    func closeEnough(_ range:ListeningRange)->Bool {
        let minAudible=max(0.12,speechTime*0.16)
        return (audible[range] ?? 0)>=minAudible && snr>=2.4
    }
    func audioHint(for range:ListeningRange)->String {
        let ratio=(audible[range] ?? 0)/max(0.01,speechTime)
        if snr>=6.0 && ratio>=0.42 {return "近处清晰"}
        if snr>=3.6 && ratio>=0.24 {return "中等清晰"}
        return "较远或偏轻，可能是旁人或背景声"
    }
    var fast="",free=""
    var command:Target?
    var utterance=Data()
    var energy:Double=0
    var began:Double?
    var lastSpeech:Double?
    var heardAt:Double?
    var finished=false
    var cancelled=false
}
enum SASEPolicy {
    static let instantEndpointSeconds: Double = 0.36
    static let settledEndpointSeconds: Double = 0.54
    static let defaultEndpointSeconds: Double = 0.88
    static let patienceEndpointSeconds: Double = 1.38
    // The audio queue only predicts a boundary. Session checks the actual app and command on MainActor.
    private static let instantPhrases: Set<String> = [
        "往下滚","往上滚","向下滚","向上滚","向上滚动","向下滚动","往上滚动","往下滚动",
        "往下滚一点","往上滚一点","向下翻页","向上翻页",
        "打开桌面","打开下载","打开文稿","打开应用程序","刷新页面","新建标签页",
        "上一个标签页","下一个标签页","返回上一页"
    ]
    private static let incomplete = [
        "和","或","以及","然后","并且","但是","如果","还是","还有","或者","再","并",
        "就","给","向","往","把","从","对","在","先","要","想","请","帮",
        "发","写","点","搜","查","买","删","改","换","开","关","看","找","问","说","打","做","天气"
    ]

    static func isAbsorbingInstantCommand(_ text: String, snr: Double, speechTime: Double, stableFor: Double) -> Bool {
        guard snr.isFinite, snr >= 4.2, speechTime.isFinite, speechTime >= 0.20,
              stableFor.isFinite, stableFor >= 0.16, !text.contains("[unk]") else { return false }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return instantPhrases.contains(clean) && !StreamDecoder.needsPausePatience(clean)
            && !incomplete.contains(where: clean.hasSuffix)
            && SafetyGuard.riskReason(action: "click", detail: text) == nil
    }

    static func isSettledCompleteUtterance(_ text: String, snr: Double, speechTime: Double, stableFor: Double) -> Bool {
        guard snr.isFinite, snr >= 4.0, speechTime.isFinite, speechTime >= 0.28,
              stableFor.isFinite, stableFor >= 0.26, !text.contains("[unk]") else { return false }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.count >= 4 && !StreamDecoder.needsPausePatience(text)
            && !incomplete.contains(where: clean.hasSuffix)
            && SafetyGuard.riskReason(action: "click", detail: text) == nil
    }

    static func pauseLimit(text: String, snr: Double, speechTime: Double, stableFor: Double,
                           silence: Double, shortEndpointMatched: Bool) -> Double {
        guard snr.isFinite, snr >= 0, speechTime.isFinite, speechTime >= 0,
              stableFor.isFinite, stableFor >= 0, silence.isFinite, silence >= 0 else { return defaultEndpointSeconds }
        if StreamDecoder.needsPausePatience(text) { return patienceEndpointSeconds }
        if silence >= 0.27, stableFor >= 0.12, shortEndpointMatched { return 0.28 }
        if isAbsorbingInstantCommand(text, snr: snr, speechTime: speechTime, stableFor: stableFor) {
            return instantEndpointSeconds
        }
        if isSettledCompleteUtterance(text, snr: snr, speechTime: speechTime, stableFor: stableFor) {
            return settledEndpointSeconds
        }
        return defaultEndpointSeconds
    }
}

enum CWSScheduler {
    static func launchThreshold(endpointSec: Double, whisperP90Sec: Double = 0.32) -> Double {
        guard endpointSec.isFinite, whisperP90Sec.isFinite else { return 0.16 }
        return max(0.14, min(endpointSec - 0.12, endpointSec - whisperP90Sec))
    }

    static func shouldLaunchAudioDraft(quiet: Double, endpointSec: Double, lastSpeech: Double?,
                                       lastExportedSpeechEnd: Double?, whisperP90Sec: Double = 0.32) -> Bool {
        guard quiet.isFinite, quiet >= 0, endpointSec.isFinite, endpointSec >= 0,
              whisperP90Sec.isFinite, whisperP90Sec >= 0,
              let end = lastSpeech, end.isFinite, end >= 0, lastExportedSpeechEnd != end else { return false }
        return quiet >= launchThreshold(endpointSec: endpointSec, whisperP90Sec: whisperP90Sec)
    }
}

final class StreamDecoder {
    static let terms=["计算器","日历","时钟","浏览器","文本 编辑","备忘录","地图"]
    static let grammar=terms.flatMap { ["打开 "+$0,"启动 "+$0,"帮 我 打开 "+$0,"请 打开 "+$0,"然后 打开 "+$0,"开启 "+$0] } +
        ["计算器 零 一 二 三 四 五 六 七 八 九 加 减 乘 除 等于","点击 显示 边 栏 隐藏 放大 缩小 上 一 页 下 一 页","不要 打开","先 不要","别 打开","不 要","停止","取消","等 一下","先 问 我","之前","请 帮 我","先 打开","然后 再 打开","打开 一下","给 我","关闭","我 想","我 需要","帮 我 看看 明天 的 日程","我 想 算 一笔 账","帮 我 记 笔记","看 看 时间","现在","麻烦","[unk]"]
    private let model:SpeechModel
    private let constrained:OpaquePointer, general:OpaquePointer
    private var snapshot=Sample()
    private var candidate:Target?,since=0.0
    private var lastReport=0.0, lastRevision=0.0
    private var fired=false
    private var duration=0.0, quiet=0.0, voiced=0.0, speechStart=0.0
    private var fastPrefix="",freePrefix=""
    private var noise:Double=0.00045
    private var peakEnvelope=0.0
    private var amplified=[Int16]()
    private var audio=Data()
    private var lastExportedSpeechEnd: Double?
    init(_ m:SpeechModel) throws {
        model=m
        let grammar=String(decoding:try JSONEncoder().encode(Self.grammar),as:UTF8.self)
        guard let c=vosk_recognizer_new_grm(m.model,16000,grammar) else {throw Problem("口令识别初始化失败")}
        guard let g=vosk_recognizer_new(m.model,16000) else {vosk_recognizer_free(c);throw Problem("转写初始化失败")}
        constrained=c;general=g
    }
    deinit {vosk_recognizer_free(constrained);vosk_recognizer_free(general)}
    private func decode(_ r:OpaquePointer,_ p:UnsafePointer<Int16>?,_ n:Int,_ prefix:inout String) -> String {
        let done=p==nil || vosk_recognizer_accept_waveform_s(r,p,Int32(n))>0
        let ptr=p==nil ? vosk_recognizer_final_result(r) : (done ? vosk_recognizer_result(r) : vosk_recognizer_partial_result(r))
        guard let ptr,let data=String(cString:ptr).data(using:.utf8),
              let obj=(try? JSONSerialization.jsonObject(with:data)) as? Obj,
              let s=obj[done ? "text":"partial"] as? String else {return prefix}
        let full=prefix+s.replacingOccurrences(of:" ",with:"")
        if done {prefix=full}
        return full
    }
    private static let hesitationSuffixes=[
        "那个","就是","然后","还有","如果","但是","因为","所以","或者","以及","并且",
        "帮我","请帮我","给我","我想","我要","我想让","麻烦","就是说","怎么说","这个",
        "嗯","呃","额","啊","哦","呢","把","让","去","在","用","的"
    ]
    static func needsPausePatience(_ text:String)->Bool {
        let clean=text.replacingOccurrences(of:"[unk]",with:"").trimmingCharacters(in:.whitespacesAndNewlines)
        guard !clean.isEmpty else {return false}
        if ["停","停止","取消","算了","继续","好的","对","是的","行","不用","收起"].contains(clean) {return false}
        if clean.count<=2 {return true}
        return hesitationSuffixes.contains(where:clean.hasSuffix)
    }
    static func pauseLimit(_ sample:Sample) -> Double {
        SASEPolicy.pauseLimit(text: sample.free, snr: sample.snr, speechTime: sample.speechTime,
            stableFor: sample.stableFor, silence: sample.silence,
            shortEndpointMatched: sample.endpoint.matches(sample.free, end: sample.lastSpeech))
    }
    func feed(_ p:UnsafePointer<Int16>,_ n:Int,at t:Double)->Sample? {
        if snapshot.finished {return nil}
        let dt=Double(n)/16000
        var power=0.0
        for i in 0..<n {let x=Double(p[i])/32768;power+=x*x}
        let rms=sqrt(power/Double(n))
        duration+=dt
        if snapshot.began==nil && audio.count>24000 {audio.removeFirst(audio.count-16000)}
        audio.append(UnsafeRawPointer(p).assumingMemoryBound(to:UInt8.self),count:n*2)
        if rms>max(0.0012,min(0.018,noise*2.7)) {
            snapshot.speechTime+=dt
            snapshot.peakRMS=max(snapshot.peakRMS,rms)
            for range in ListeningRange.allCases where rms>=max(range.floor,noise*4) {
                snapshot.audible[range,default:0]+=dt
            }
            voiced+=dt; quiet=0
            if snapshot.began==nil && voiced>=0.075 {snapshot.began=t-voiced; speechStart=duration-voiced}
            if snapshot.lastSpeech != t {lastExportedSpeechEnd=nil}
            snapshot.lastSpeech=t
        } else {
            quiet+=dt;noise=0.96*noise+0.04*rms
            snapshot.noiseFloor=noise
            if snapshot.began==nil {voiced=0}
        }
        snapshot.energy=min(1,sqrt(rms*8))
        // Preserve short quiet prefixes (including negations). Track the peak
        // with fast attack and slow release to avoid pumping between syllables.
        peakEnvelope=max(rms,peakEnvelope*exp(-dt/0.60))
        let gain=min(8,max(1,0.035/max(0.0001,peakEnvelope)))
        let f:String,g:String
        if gain>1.01 {
            if amplified.count<n {amplified=Array(repeating:0,count:n)}
            for i in 0..<n {amplified[i]=Int16(clamping:Int(Double(p[i])*gain))}
            (f,g)=amplified.withUnsafeBufferPointer { buf in
                (decode(constrained,buf.baseAddress,n,&fastPrefix),decode(general,buf.baseAddress,n,&freePrefix))
            }
        } else {
            f=decode(constrained,p,n,&fastPrefix)
            g=decode(general,p,n,&freePrefix)
        }
        let changed=f != snapshot.fast || g != snapshot.free
        if g != snapshot.free {lastRevision=duration}
        snapshot.stableFor=duration-lastRevision
        snapshot.silence=quiet
        snapshot.fast=f;snapshot.free=g
        // The closed grammar can confuse “你去” with “取消”. Never cut off
        // a conflicting unrestricted transcript based on that guess alone.
        if g=="停止" || g=="取消" {
            snapshot.cancelled=true;snapshot.finished=true;return snapshot
        }
        let next=Target.blocked(g) ? nil : Target.leading(f)
        if next != candidate {candidate=next;since=duration}
        snapshot.command=nil
        if let next,!fired,duration-since>=0.235,snapshot.began != nil {
            fired=true;snapshot.command=next;snapshot.heardAt=now()
        }
        let silenceLimit=Self.pauseLimit(snapshot)
        if (quiet>=silenceLimit && snapshot.began != nil) ||
           (snapshot.began != nil && duration-speechStart>=15) ||
           (snapshot.began == nil && duration>=15) {
            snapshot.shortEndpoint=(silenceLimit == 0.28) && quiet>=silenceLimit
            return finish()
        }
        let exportDraft = snapshot.began != nil && CWSScheduler.shouldLaunchAudioDraft(
            quiet: quiet, endpointSec: silenceLimit, lastSpeech: snapshot.lastSpeech,
            lastExportedSpeechEnd: lastExportedSpeechEnd)
        if exportDraft || changed || snapshot.command != nil || t-lastReport>=0.065 {
            lastReport=t
            var event=snapshot
            if exportDraft {
                event.utterance=audio
                lastExportedSpeechEnd=snapshot.lastSpeech
            }
            return event
        }
        return nil
    }
    func finish()->Sample {
        if !snapshot.finished {
            snapshot.fast=decode(constrained,nil,0,&fastPrefix)
            snapshot.free=decode(general,nil,0,&freePrefix)
            snapshot.finished=true
            snapshot.cancelled=snapshot.free=="停止" || snapshot.free=="取消" ||
                (snapshot.free.isEmpty && ["取消","停止"].contains(snapshot.fast))
            snapshot.utterance=audio
            snapshot.command=nil
        }
        return snapshot
    }
}
// Owned by the serial audio queue. A sentence boundary resets only ASR,
// leaving the audio engine and tap in place for the next utterance.
final class ConversationDecoder {
    private let model: SpeechModel
    private var current: StreamDecoder
    init(_ model: SpeechModel) throws {
        self.model=model
        current=try StreamDecoder(model)
    }
    func feed(_ samples: UnsafePointer<Int16>,_ count: Int,at time: Double) throws -> Sample? {
        guard let event=current.feed(samples,count,at:time) else {return nil}
        if event.finished {current=try StreamDecoder(model)}
        return event
    }
}

final class Resampler {
    let dest=AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false)!
    let converter:AVAudioConverter
    init(_ input:AVAudioFormat) throws {
        guard input.sampleRate>0,input.channelCount>0,let c=AVAudioConverter(from:input,to:dest) else {throw Problem("没有可用的输入设备，请检查系统声音设置")}
        converter=c
    }
    func convert(_ buffer:AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let size=AVAudioFrameCount(ceil(Double(buffer.frameLength)*16000/buffer.format.sampleRate))+64
        let pcm=AVAudioPCMBuffer(pcmFormat:dest,frameCapacity:size)!
        var provided=false
        var error:NSError?
        let state=converter.convert(to:pcm,error:&error){ _,status in
            if provided {status.pointee = .noDataNow;return nil}
            provided=true;status.pointee = .haveData;return buffer
        }
        if let error {throw error}
        if state == .error {throw Problem("音频转换失败")}
        return pcm
    }
}
// Measure the input buffer independently of the recognition queue. Keep short
// syllables visible even when Core Audio coalesces several 20 ms frames.
struct VoiceMeter {
    private var peakLevel=0.0
    private var age=0.0
    mutating func read(_ buffer:AVAudioPCMBuffer)->Double {
        guard let data=buffer.floatChannelData?[0] else {return 0}
        let count=Int(buffer.frameLength), rate=buffer.format.sampleRate
        let step=max(1,Int(rate*0.02))
        var peak=0.0
        for i in stride(from:0,to:count,by:step) {
            let end=min(count,i+step)
            var power=0.0
            for j in i..<end {let v=Double(data[j]);power+=v*v}
            peak=max(peak,sqrt(power/Double(end-i)))
        }
        // Hold short syllables across pauses, then fade smoothly to silence.
        let input=max(0,(sqrt(peak)-0.029)*5.6)
        let target=input/sqrt(1+input*input)
        age+=Double(count)/rate
        let t=min(1,max(0,(age-0.32)/0.60))
        let level=peakLevel*(1-t*t*(3-2*t))
        if target>=level {
            peakLevel=target
            age=0
            return target
        }
        return level
    }
}

final class Microphone {
    private let engine=AVAudioEngine()
    private let queue=DispatchQueue(label:"groudig.decoding",qos:.userInitiated)
    private var installed=false
    private var meter=VoiceMeter()
    func start(_ model:SpeechModel,onLevel:@escaping (Double)->Void,handler:@escaping (Result<Sample,Error>)->Void) throws {
        let node=engine.inputNode
        let fmt=node.outputFormat(forBus:0)
        let converter=try Resampler(fmt)
        let stream=try ConversationDecoder(model)
        node.installTap(onBus:0,bufferSize:AVAudioFrameCount(fmt.sampleRate*0.02),format:fmt) { [weak self] b,_ in
            let arrival=now()
            guard let copy=AVAudioPCMBuffer(pcmFormat:b.format,frameCapacity:b.frameLength), b.frameLength>0 else {return}
            copy.frameLength=b.frameLength
            let source=UnsafeMutableAudioBufferListPointer(b.mutableAudioBufferList)
            let target=UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for i in source.indices {memcpy(target[i].mData!,source[i].mData!,Int(source[i].mDataByteSize))}
            if let self {
                let level=self.meter.read(b)
                DispatchQueue.main.async {onLevel(level)}
            }
            self?.queue.async {
                do {
                    let pcm=try converter.convert(copy)
                    let total=Int(pcm.frameLength)
                    for i in stride(from:0,to:total,by:320) {
                        let count=min(320,total-i)
                        let t=arrival-Double(total-i-count)/16000
                        if let sample=try stream.feed(pcm.int16ChannelData![0]+i,count,at:t){
                            DispatchQueue.main.async {handler(.success(sample))}
                        }
                    }
                }catch { DispatchQueue.main.async{handler(.failure(error))} }
            }
        }
        installed=true;engine.prepare();try engine.start()
    }
    func stop() {
        if installed {engine.inputNode.removeTap(onBus:0);installed=false}
        engine.stop()
    }
}
