
// Linked into a separate test executable with Session.swift. Only the audio source changes.
@main
@MainActor
enum Replay {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let session = Session()
            var passed = false
            do {
                let started = now()
                session.model = try SpeechModel()
                session.connect()
                while session.connecting && now()-started<60 {try await Task.sleep(nanoseconds:50_000_000)}
                guard session.heReady else {throw Problem("He: "+session.extra)}
                if CommandLine.arguments.contains("--search") {
                    try await session.searchReplay()
                    session.quit()
                    exit(0)
                }
                print("ACP ready after",ms(now()-started),"ms")
                if CommandLine.arguments.contains("--compare-early") {
                    try await session.compareEarly()
                } else {try await session.continuousReplay()}
                passed=true
            } catch {print("ERROR",error.localizedDescription)}
            session.quit()
            try? await Task.sleep(nanoseconds:400_000_000)
            exit(passed ? 0:1)
        }
        app.run()
    }
}

extension Session {
    func searchReplay() async throws {
        guard let model else {throw Problem("Missing model")}
        let stream=try ConversationDecoder(model)
        var urls=[URL]()
        openSearch={ urls.append($0);return true }
        micOn=true
        let file=try AVAudioFile(forReading:URL(fileURLWithPath:"Test/search.aiff"))
        let converter=try Resampler(file.processingFormat)
        let sample=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:441)!
        let silence=[Int16](repeating:0,count:320)
        for frame in 0..<350 {
            let event:Sample?
            if frame>=60 && file.framePosition<file.length {
                try file.read(into:sample,frameCount:441)
                let pcm=try converter.convert(sample)
                event=try stream.feed(pcm.int16ChannelData![0],Int(pcm.frameLength),at:now())
            } else {event=try silence.withUnsafeBufferPointer {try stream.feed($0.baseAddress!,320,at:now())}}
            if let event {
                guard event.command==nil else {throw Problem("Unexpected application")}
                receive(event)
                if event.finished {break}
            }
            try await Task.sleep(nanoseconds:20_000_000)
        }
        await pressing?.value
        guard urls.count==1,urls.first?.absoluteString.lowercased()=="https://www.google.com/search?q=skydive",
              micOn,planned.isEmpty,!thinking,!appBusy else {throw Problem("Search failed: "+status)}
        print("PASS",transcript,urls[0],feedback,"continuous",micOn)
        cancel()
    }
    func compareEarly() async throws {
        guard let model else {throw Problem("Missing model")}
        for early in [false,true] {
            earlyPlanning=early
            requestedReset()
            micOn=true
            var actions=0
            desktopAction={ _,_,_,decision in
                actions+=1
                print("Dry run",decision)
                return "未执行"
            }
            openSearch={ _ in actions+=1;return true }
            try await replay("pair",ConversationDecoder(model))
            guard planned.isEmpty,confirmed.isEmpty,
                  trace.contains(where:{$0.label.contains("提前送入 He")})==early else {
                throw Problem("Unexpected local execution or preview")
            }
            print("Preview",early,"validated actions",actions)
            requestedReset()
            let prior=actions
            try await replay("block",ConversationDecoder(model))
            guard actions==prior else {throw Problem("Executed a negated request")}
        }
        cancel()
    }
    func continuousReplay() async throws {
        guard let model else {throw Problem("Missing model")}
        let decoder=try ConversationDecoder(model)
        micOn=true
        route = .offline
        try await replay("block",decoder)
        let zeros=[Int16](repeating:0,count:320)
        let start=now()
        for i in 1...850 {
            let delay=start+Double(i)*0.02-now()
            if delay>0 {try await Task.sleep(nanoseconds:UInt64(delay*1e9))}
            if let s=try zeros.withUnsafeBufferPointer({try decoder.feed($0.baseAddress!,320,at:now())}) {receive(s)}
        }
        guard micOn,sentenceCount==1,!thinking else {throw Problem("Quiet interval failed")}
        print("PASS 17s quiet")
        try await replay("pair",decoder)
        try await replay("block",decoder)
        guard micOn,sentenceCount==3 else {throw Problem("Lost or extra utterance")}
        toggleMic()
        var late=Sample()
        late.fast="打开计算器";late.began=now();late.command = .calculator
        receive(late)
        guard !busy,sentenceCount==3,planned.isEmpty else {throw Problem("Late command after stop")}
        print("PASS 3 utterances, 1 stream, late event ignored")
    }
    func replay(_ name:String,_ decoder:ConversationDecoder) async throws {
        guard micOn else {throw Problem("Mic stopped")}
        let url=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("Test/"+name+".aiff")
        let file=try AVAudioFile(forReading:url)
        let converter=try Resampler(file.processingFormat)
        let chunk=AVAudioFrameCount(file.processingFormat.sampleRate*0.020)
        guard let block=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:chunk) else {throw Problem("No buffer")}
        let count=sentenceCount
        let start=now()
        origin=start
        var lag=0.0
        var sent:Double?
        var text=""
        var time=0.0
        var traceCount=0
        func flush(){
            while traceCount<trace.count {
                let row=trace[traceCount]
                print(name,row.time,row.label)
                traceCount+=1
            }
        }
        print("TEST",name,"duration_ms",ms(Double(file.length)/file.processingFormat.sampleRate))
        while micOn && sentenceCount==count && time<8 {
            if file.framePosition<file.length {
                try file.read(into:block,frameCount:chunk)
                time=Double(file.framePosition)/file.processingFormat.sampleRate
            } else {
                block.frameLength=chunk
                let buffers=UnsafeMutableAudioBufferListPointer(block.mutableAudioBufferList)
                for b in buffers {memset(b.mData!,0,Int(b.mDataByteSize))}
                time+=0.020
            }
            let due=start+time
            let delay=due-now()
            if delay>0 {try await Task.sleep(nanoseconds:UInt64(delay*1e9))}
            let arrival=now()
            lag=max(lag,arrival-due)
            let pcm=try converter.convert(block)
            if pcm.frameLength>0, let event=try decoder.feed(pcm.int16ChannelData![0],Int(pcm.frameLength),at:arrival) {
                if let cmd=event.command,cmd != .calculator || name=="block" {throw Problem("Unexpected local action")}
                if event.finished && !event.cancelled {
                    if name=="pair" && Self.choose(event) != "打开计算器然后打开日历" {throw Problem("Unexpected transcript "+Self.choose(event))}
                    if name=="block" && !Target.blocked(Self.choose(event)) {throw Problem("Missed negation")}
                }
                receive(event)
                if thinking && sent==nil {sent=now()}
                if text != transcript {text=transcript;print(name,"partial",ms(now()-start),text)}
            }
            flush()
        }
        while (thinking || appBusy) && now()-start<50 {
            try await Task.sleep(nanoseconds:10_000_000)
            flush()
        }
        flush()
        for target in [Target.calculator, .calendar] {
            let apps=NSRunningApplication.runningApplications(withBundleIdentifier:target.spec.1)
            print(name,target.rawValue,"running",apps.count,"ready",apps.contains{$0.isFinishedLaunching},"active",apps.contains{$0.isActive})
        }
        print(name,"status",status,"max_feed_lag_ms",ms(lag))
        if route != .offline {
            guard micOn,!appBusy,planned.isEmpty,confirmed.isEmpty else {throw Problem("Unexpected local action")}
            return
        }
        if name=="block" {
            guard micOn,!thinking,!appBusy,planned.isEmpty,confirmed.isEmpty,sent==nil else {throw Problem("Negative control failed")}
        } else {
            if let firstAction,let detected,let lastVoice,let applied,let heFirst,let sent {
                print("first_ms",ms(firstAction-detected),"local_activation_ms",ms(applied),"before_end_ms",ms(lastVoice-firstAction),"speech_end_to_he_ms",ms(sent-lastVoice),"he_ttft_ms",ms(heFirst))
            }
            guard micOn,!thinking,!appBusy, confirmed == [.calculator] else {throw Problem("Unconfirmed actions: "+confirmed.map(\.rawValue).joined(separator:","))}
        }
        print("PASS",name)
    }
}
