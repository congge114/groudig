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
}
