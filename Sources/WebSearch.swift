import Foundation

enum WebSearch {
    static func url(_ query: String) -> URL? {
        guard (1...160).contains(query.count) else { return nil }
        var components = URLComponents(string: "https://www.google.com/search")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    static func recognize(_ pcm: Data) throws -> String {
        try recognize(pcm, prompt: WhisperModelCatalog.bilingualPrompt)
    }

    static func recognize(_ pcm: Data, prompt: String) throws -> String {
        guard !pcm.isEmpty,
              let modelURL = WhisperModelCatalog.shared.activeModelURL()
                  ?? Bundle.main.resourceURL?.appendingPathComponent("whisper-base.bin"),
              FileManager.default.fileExists(atPath: modelURL.path),
              let helper = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("whisper-cli") else {
            throw Problem("没有收到搜索语音")
        }

        var audio = Data("RIFF".utf8)
        func add<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { audio.append(contentsOf: $0) }
        }
        add(UInt32(pcm.count + 36))
        audio.append(Data("WAVEfmt ".utf8)); add(UInt32(16)); add(UInt16(1)); add(UInt16(1))
        add(UInt32(16000)); add(UInt32(32000)); add(UInt16(2)); add(UInt16(16))
        audio.append(Data("data".utf8)); add(UInt32(pcm.count)); audio.append(pcm)

        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = helper
        var args = [
            "-m", modelURL.path,
            "-l", "zh",
            "-t", String(WhisperModelCatalog.optimalThreadCount),
            "-sns"
        ]
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrompt.isEmpty {
            args.append(contentsOf: ["--prompt", trimmedPrompt])
        }
        args.append(contentsOf: ["-np", "-nt", "-otxt", "-of", "-", "-f", "-"])
        process.arguments = args
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        try process.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: audio)
        } catch {
            try? input.fileHandleForWriting.close()
            throw error
        }
        try input.fileHandleForWriting.close()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let raw = String(decoding: result, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw Problem("没有听清") }
        let cleaned = cleanTranscript(raw)
        guard !cleaned.isEmpty else { throw Problem("没有听清") }
        return cleaned
    }

    /// Converts Traditional Chinese to Simplified, strips Whisper non-speech bracket markers,
    /// and cleans stray CJK spacing while preserving English word spacing (e.g. "VS Code").
    static func cleanTranscript(_ raw: String) -> String {
        let simplified = raw.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? raw
        // Drop Whisper non-speech tags such as [BLANK_AUDIO], [音乐], (音乐), (沉默).
        let withoutMarkers = simplified.replacingOccurrences(
            of: #"(\[[^\]]{1,24}\]|\((?:音乐|掌声|笑声|沉默|静音|背景音|BLANK_AUDIO)\)|（(?:音乐|掌声|笑声|沉默|静音|背景音)）)"#,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )
        // Normalize newlines/tabs/repeated spaces into single spaces.
        let collapsed = withoutMarkers
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }

        // Remove accidental spaces inserted between adjacent CJK characters or CJK punctuation,
        // while keeping spaces between English/Latin tokens intact.
        let scalars = Array(collapsed.unicodeScalars)
        var out = ""
        out.reserveCapacity(collapsed.count)
        for i in scalars.indices {
            let s = scalars[i]
            if s == " ", i > 0, i + 1 < scalars.count {
                let prev = scalars[i - 1]
                let next = scalars[i + 1]
                if isCJKOrFullwidthPunctuation(prev) && isCJKOrFullwidthPunctuation(next) {
                    continue
                }
            }
            out.unicodeScalars.append(s)
        }

        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        // Reject outputs that contain only punctuation/symbols with no spoken content.
        let hasContent = trimmed.contains { $0.isLetter || $0.isNumber }
        return hasContent ? trimmed : ""
    }

    private static func isCJKOrFullwidthPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, // CJK Symbols and Punctuation
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF00...0xFFEF: // Halfwidth and Fullwidth Forms
            return true
        default:
            return false
        }
    }
}
