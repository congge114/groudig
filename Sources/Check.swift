import AVFoundation
import AppKit

@MainActor
enum Check {
    static func run(live:Bool){
        do {
            let model=try SpeechModel()
            let folder=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("Test")
            var pair=""
            for test in ["pair","block","intent"] {
                let file=try AVAudioFile(forReading:folder.appendingPathComponent(test+".aiff"))
                let converter=try Resampler(file.processingFormat)
                let block=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:441)!
                let decoder=try StreamDecoder(model)
                var hits=[Target]()
                var last=Sample()
                let origin=now()
                while file.framePosition<file.length {
                    try file.read(into:block,frameCount:441)
                    let pcm=try converter.convert(block)
                    let t=Double(file.framePosition)/file.processingFormat.sampleRate
                    if let event=decoder.feed(pcm.int16ChannelData![0],Int(pcm.frameLength),at:origin+t) {
                        last=event
                        if let c=event.command {hits.append(c);print("hit",c.rawValue,ms(t))}
                    }
                }
                if !last.finished {last=decoder.finish()}
                let s=Session.choose(last)
                print(test,"fast:",last.fast,"free:",last.free,"chosen:",s)
                if test=="pair" {
                    guard hits == [.calculator],s.contains("日历") else {throw Problem("双应用识别失败")}
                    pair=s
                }
                if test=="block" && (!hits.isEmpty || !Target.blocked(s)){throw Problem("否定指令失败")}
            }
            guard (try? Helium.parse("{\"apps\":[\"shell\"]}"))==nil else {throw Problem("白名单测试失败")}
            print("Offline check OK")
            if !live {exit(0)}
            let client=Helium()
            let command=pair
            client.connect{result in
                do {
                    try result.get()
                    client.plan(command,done:[.calculator]) { outcome in
                        do {
                            let plan=try outcome.get()
                            print("HE",plan.apps.map(\.rawValue),"first",ms(plan.first ?? 0),"total",ms(plan.elapsed))
                            client.close()
                            guard plan.apps == [.calendar] else {throw Problem("He 计划不符")}
                            let t=now()
                            Session.activate(.calculator){ok in
                                print("Calculator active",ok,ms(now()-t))
                                exit(ok ? 0:1)
                            }
                        } catch {print(error.localizedDescription);client.close();exit(1)}
                    }
                }catch{print(error.localizedDescription);client.close();exit(1)}
            }
        } catch {print(error.localizedDescription);exit(1)}
    }

    static func appReadinessSummaryLine(_ record: AppReadinessRecord?) -> String {
        guard let record else {
            return "  [i] Groudig.app 权限快照 — 尚未生成 App 权限快照（请打开一次 Groudig.app）"
        }
        let ax = record.accessibility ? "✓" : "✗"
        let sr = record.screenRecording ? "✓" : "✗"
        let he = record.heReady ? "✓" : "✗"
        let problemsText = record.problems.isEmpty ? "无异常" : "待处理: \(record.problems.joined(separator: ", "))"
        return "  [i] Groudig.app 权限快照（v\(record.appVersion) · \(record.checkedAt)）— 辅助功能:\(ax) 录屏:\(sr) 麦克风:\(record.microphone) He:\(he)（\(problemsText)）"
    }

    @discardableResult
    static func runDoctor(exitOnFinish: Bool = true) -> Int32 {
        let report = GroudigDoctor.run()
        let readiness = AppReadinessRecord.load()
        print(report.formatted())
        print("")
        print("App 自身权限快照（与终端 TCC 独立）：")
        print(appReadinessSummaryLine(readiness))
        let code: Int32 = report.allPassed ? 0 : 1
        if exitOnFinish { exit(code) }
        return code
    }

    @discardableResult
    static func runReplay(path: String? = nil, exitOnFinish: Bool = true) -> Int32 {
        let url: URL
        if let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        } else {
            url = ActionClock.defaultLogURL
        }
        do {
            let summary = try ClockReplay.summarizeFile(at: url)
            print(ClockReplay.format(summary, sourcePath: url.path))
            if exitOnFinish { exit(0) }
            return 0
        } catch {
            fputs("读取时钟日志失败（\(url.path)）：\(error.localizedDescription)\n", stderr)
            if exitOnFinish { exit(1) }
            return 1
        }
    }
}
