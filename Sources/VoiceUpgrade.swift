import AVFoundation
import Foundation

// MARK: - Whisper Model Catalog & Async Downloader

enum WhisperTier: String, CaseIterable, Identifiable, Codable {
    case auto
    case base
    case small
    case largeV3Turbo

    var id: String { rawValue }

    var fileName: String? {
        switch self {
        case .auto: return nil
        case .base: return "whisper-base.bin"
        case .small: return "ggml-small-q5_1.bin"
        case .largeV3Turbo: return "ggml-large-v3-turbo-q5_0.bin"
        }
    }

    var downloadURL: URL? {
        switch self {
        case .auto, .base:
            return nil
        case .small:
            return URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin")
        case .largeV3Turbo:
            return URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")
        }
    }

    var isDownloadable: Bool {
        downloadURL != nil
    }

    var estimatedSizeMB: Int {
        switch self {
        case .auto: return 0
        case .base: return 57
        case .small: return 190
        case .largeV3Turbo: return 574
        }
    }

    /// Minimum valid size on disk to guard against truncated or empty files.
    var minimumValidBytes: Int64 {
        switch self {
        case .auto: return 0
        case .base: return 20_000_000
        case .small: return 100_000_000
        case .largeV3Turbo: return 350_000_000
        }
    }

    var shortName: String {
        switch self {
        case .auto: return "自动"
        case .base: return "Base"
        case .small: return "Small Q5_1"
        case .largeV3Turbo: return "Large-v3 Turbo"
        }
    }

    var displayName: String {
        switch self {
        case .auto: return "自动（优先最高精度）"
        case .base: return "Base（内置 · 约 57MB）"
        case .small: return "Small Q5_1（中英高精度 · 约 190MB）"
        case .largeV3Turbo: return "Large-v3 Turbo Q5_0（旗舰中英 · 约 574MB）"
        }
    }
}

final class WhisperModelCatalog {
    static let shared = WhisperModelCatalog()
    private static let selectedTierKey = "GroudigWhisperTier"

    /// Concise Simplified Chinese + English macOS prompt to guide Whisper on mixed-language commands
    /// without turning common app and tech names into Chinese homophones.
    static let bilingualPrompt = "以下是简体中文与英文混合的 macOS 语音指令，常见应用和术语：Safari、Chrome、Finder、Figma、VS Code、Terminal、ChatGPT、Claude、Skydive、Groudig、Dock、Spotlight、Slack、Notion、GitHub、微信、飞书、备忘录、日历、计算器。"

    /// Optimal thread count for whisper-cli on Apple Silicon (4 threads avoids efficiency-core contention).
    static var optimalThreadCount: Int {
        max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))
    }

    private let lock = NSLock()
    private var activeDownloads: [WhisperTier: URLSessionDownloadTask] = [:]

    private init() {}

    var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Groudig", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    var selectedTier: WhisperTier {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Self.selectedTierKey),
                  let tier = WhisperTier(rawValue: raw) else {
                return .auto
            }
            return tier
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.selectedTierKey)
        }
    }

    func bundledBaseModelURL() -> URL? {
        Bundle.main.resourceURL?.appendingPathComponent("whisper-base.bin")
    }

    func modelURL(for tier: WhisperTier) -> URL? {
        switch tier {
        case .auto:
            return activeModelURL()
        case .base:
            return bundledBaseModelURL()
        case .small, .largeV3Turbo:
            guard let fileName = tier.fileName else { return nil }
            return modelsDirectory.appendingPathComponent(fileName)
        }
    }

    func isInstalled(_ tier: WhisperTier) -> Bool {
        if tier == .auto {
            return activeModelURL() != nil
        }
        guard let url = modelURL(for: tier) else { return false }
        return isValidModelFile(at: url, minimumBytes: tier.minimumValidBytes)
    }

    /// Resolves the actual concrete model tier that will be used for recognition.
    func resolvedTier() -> WhisperTier {
        let preference = selectedTier
        if preference != .auto, isInstalled(preference) {
            return preference
        }
        for candidate in [WhisperTier.largeV3Turbo, .small, .base] where isInstalled(candidate) {
            return candidate
        }
        return .base
    }

    /// Returns the best available model file URL, always falling back cleanly to bundled `whisper-base.bin`.
    func activeModelURL() -> URL? {
        let preference = selectedTier
        if preference != .auto,
           let preferredURL = modelURL(for: preference),
           isValidModelFile(at: preferredURL, minimumBytes: preference.minimumValidBytes) {
            return preferredURL
        }
        for candidate in [WhisperTier.largeV3Turbo, .small] {
            if let url = modelURL(for: candidate),
               isValidModelFile(at: url, minimumBytes: candidate.minimumValidBytes) {
                return url
            }
        }
        return bundledBaseModelURL()
    }

    func activeModelDescription() -> String {
        let active = resolvedTier()
        let autoSuffix = selectedTier == .auto ? "（自动）" : ""
        switch active {
        case .largeV3Turbo:
            return "Large-v3 Turbo Q5_0\(autoSuffix)"
        case .small:
            return "Small Q5_1\(autoSuffix)"
        case .base, .auto:
            return "Base 内置\(autoSuffix)"
        }
    }

    func isDownloading(_ tier: WhisperTier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeDownloads[tier] != nil
    }

    func cancelDownload(_ tier: WhisperTier? = nil) {
        lock.lock()
        let tasks: [URLSessionDownloadTask]
        if let tier {
            tasks = activeDownloads[tier].map { [$0] } ?? []
            activeDownloads.removeValue(forKey: tier)
        } else {
            tasks = Array(activeDownloads.values)
            activeDownloads.removeAll()
        }
        lock.unlock()
        for task in tasks {
            task.cancel()
        }
    }

    func removeModel(_ tier: WhisperTier) throws {
        guard tier.isDownloadable, let url = modelURL(for: tier) else {
            throw Problem("内置模型不可删除")
        }
        cancelDownload(tier)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Safely downloads a Whisper model from Hugging Face into `~/Library/Application Support/Groudig/models/`
    /// using a temporary staging file, size validation, atomic rename, and full Task cancellation support.
    func download(_ tier: WhisperTier, progress: @escaping (Double) -> Void) async throws {
        guard tier.isDownloadable, let remoteURL = tier.downloadURL, let fileName = tier.fileName else {
            throw Problem("该模型无需下载")
        }
        if isInstalled(tier) {
            progress(1.0)
            return
        }

        let directory = modelsDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destinationURL = directory.appendingPathComponent(fileName)
        let partURL = directory.appendingPathComponent(".\(fileName).\(UUID().uuidString).part")

        let proxy = ModelDownloadProxy(
            destinationURL: destinationURL,
            partURL: partURL,
            minimumValidBytes: tier.minimumValidBytes,
            onProgress: progress
        )

        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: proxy, delegateQueue: nil)
        let task = session.downloadTask(with: remoteURL)

        let previous: URLSessionDownloadTask? = lock.withLock {
            activeDownloads.updateValue(task, forKey: tier)
        }
        previous?.cancel()

        defer {
            lock.withLock {
                if activeDownloads[tier] === task {
                    activeDownloads.removeValue(forKey: tier)
                }
            }
            session.finishTasksAndInvalidate()
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                proxy.attach(continuation: continuation, session: session)
                if Task.isCancelled {
                    proxy.cancel(task: task)
                    return
                }
                task.resume()
            }
        } onCancel: {
            proxy.cancel(task: task)
        }
    }

    private func isValidModelFile(at url: URL, minimumBytes: Int64) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            return false
        }
        return size >= minimumBytes
    }
}

private final class ModelDownloadProxy: NSObject, URLSessionDownloadDelegate {
    private let destinationURL: URL
    private let partURL: URL
    private let minimumValidBytes: Int64
    private let onProgress: (Double) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private weak var session: URLSession?
    private var finished = false
    private var lastReportedFraction: Double = -1
    private var lastReportTime: Double = 0

    init(
        destinationURL: URL,
        partURL: URL,
        minimumValidBytes: Int64,
        onProgress: @escaping (Double) -> Void
    ) {
        self.destinationURL = destinationURL
        self.partURL = partURL
        self.minimumValidBytes = minimumValidBytes
        self.onProgress = onProgress
        super.init()
    }

    func attach(continuation: CheckedContinuation<Void, Error>, session: URLSession) {
        lock.lock()
        self.continuation = continuation
        self.session = session
        lock.unlock()
    }

    func cancel(task: URLSessionDownloadTask) {
        task.cancel()
        try? FileManager.default.removeItem(at: partURL)
        resolve(with: .failure(CancellationError()))
    }

    private func resolve(with result: Result<Void, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let activeSession = session
        session = nil
        lock.unlock()

        if case .failure = result {
            activeSession?.invalidateAndCancel()
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(0.99, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        let t = now()
        lock.lock()
        let shouldEmit = !finished && (fraction - lastReportedFraction >= 0.005 || t - lastReportTime >= 0.12)
        if shouldEmit {
            lastReportedFraction = fraction
            lastReportTime = t
        }
        lock.unlock()
        if shouldEmit {
            onProgress(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: partURL) }

        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            resolve(with: .failure(Problem("模型下载失败（HTTP \(http.statusCode)）")))
            return
        }

        do {
            if fm.fileExists(atPath: partURL.path) {
                try fm.removeItem(at: partURL)
            }
            try fm.moveItem(at: location, to: partURL)

            let attrs = try fm.attributesOfItem(atPath: partURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            guard size >= minimumValidBytes else {
                resolve(with: .failure(Problem("下载的模型文件不完整，请重试")))
                return
            }

            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: partURL)
            } else {
                try fm.moveItem(at: partURL, to: destinationURL)
            }

            onProgress(1.0)
            resolve(with: .success(()))
        } catch {
            resolve(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        try? FileManager.default.removeItem(at: partURL)
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            resolve(with: .failure(CancellationError()))
        } else {
            resolve(with: .failure(Problem("模型下载中断：\(error.localizedDescription)")))
        }
    }
}

// MARK: - Natural macOS Chinese Voice Selector

enum NaturalVoiceSelector {
    private static let supportedLocalePrefixes = ["zh-CN", "zh-TW", "zh-HK"]

    /// Returns all installed zh-CN / zh-TW / zh-HK voices sorted from highest naturalness to lowest.
    static func rankedChineseVoices() -> [AVSpeechSynthesisVoice] {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            let normalized = voice.language.replacingOccurrences(of: "_", with: "-")
            return supportedLocalePrefixes.contains { prefix in
                normalized.caseInsensitiveCompare(prefix) == .orderedSame
                    || normalized.lowercased().hasPrefix(prefix.lowercased() + "-")
            }
        }
        return voices.sorted { lhs, rhs in
            let ls = rankScore(for: lhs)
            let rs = rankScore(for: rhs)
            if ls != rs { return ls > rs }
            return lhs.identifier < rhs.identifier
        }
    }

    /// Selects the highest-quality Chinese voice available on this Mac:
    /// `.premium` > `.enhanced` > Siri/Tingting/Yue/Meijia > default (avoiding robotic Eloquence voices).
    static func bestChineseVoice() -> AVSpeechSynthesisVoice? {
        rankedChineseVoices().first ?? AVSpeechSynthesisVoice(language: "zh-CN")
    }

    /// Human-readable label for the selected Chinese voice (suitable for settings/status display).
    static func bestVoiceLabel() -> String {
        guard let voice = bestChineseVoice() else { return "系统默认中文" }
        return label(for: voice)
    }

    static func label(for voice: AVSpeechSynthesisVoice) -> String {
        let id = voice.identifier.lowercased()
        let qualityText: String
        switch voice.quality {
        case .premium:
            qualityText = "高级"
        case .enhanced:
            qualityText = "增强"
        default:
            qualityText = "标准"
        }
        let siriPrefix = (id.contains("siri") || id.contains("natural")) && !voice.name.lowercased().contains("siri")
            ? "Siri "
            : ""
        return "\(siriPrefix)\(voice.name)（\(voice.language) · \(qualityText)）"
    }

    /// Recommended speaking rate tuned for neural vs. compact voices.
    static func tunedRate(for voice: AVSpeechSynthesisVoice?) -> Float {
        guard let voice else { return 0.52 }
        switch voice.quality {
        case .premium, .enhanced:
            return 0.51
        default:
            return 0.53
        }
    }

    /// Recommended pitch multiplier (keep neural voices natural at 1.0).
    static func tunedPitch(for voice: AVSpeechSynthesisVoice?) -> Float {
        guard let voice else { return 1.0 }
        switch voice.quality {
        case .premium, .enhanced:
            return 1.0
        default:
            return 1.02
        }
    }

    static func rankScore(for voice: AVSpeechSynthesisVoice) -> Int {
        let id = voice.identifier.lowercased()
        let name = voice.name.lowercased()
        let lang = voice.language.replacingOccurrences(of: "_", with: "-").lowercased()

        var score = 0

        // 1. Quality tier dominates: premium > enhanced > default.
        switch voice.quality {
        case .premium:
            score += 3000
        case .enhanced:
            score += 2000
        default:
            score += 1000
        }

        // 2. Heavily deprioritize novelty/robotic Eloquence voices.
        if id.contains("eloquence") || id.contains("speech.synthesis.voice.") {
            score -= 600
        }

        // 3. Prefer Siri / natural neural voices and known natural Mandarin/Cantonese voices.
        if id.contains("siri") || id.contains("natural") {
            score += 320
        }
        if name.contains("tingting") || id.contains("tingting") || name.contains("婷婷") {
            score += 240
        } else if name.contains("yue") || id.contains("yue") || name.contains("悦") {
            score += 235
        } else if ["linfei", "shanshan", "li-mu", "yu-shu", "lili", "binbin", "zoe"].contains(where: { id.contains($0) || name.contains($0) }) {
            score += 220
        } else if name.contains("meijia") || id.contains("meijia") || name.contains("美佳") {
            score += 180
        } else if name.contains("sinji") || id.contains("sinji") || name.contains("善怡") {
            score += 160
        }

        // 4. Packaging fidelity tie-breaker.
        if id.contains("premium") {
            score += 60
        } else if id.contains("enhanced") {
            score += 40
        } else if id.contains("compact") && !id.contains("super-compact") {
            score += 25
        } else if id.contains("super-compact") {
            score += 5
        }

        // 5. Locale preference within same quality tier: zh-CN > zh-TW > zh-HK.
        if lang.hasPrefix("zh-cn") {
            score += 90
        } else if lang.hasPrefix("zh-tw") {
            score += 40
        } else if lang.hasPrefix("zh-hk") {
            score += 20
        }

        return score
    }
}

// MARK: - Sentence Speech Queue (Low-Latency First Clause + Clean Interruption)

@MainActor
final class SentenceSpeechQueue: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer: AVSpeechSynthesizer
    private var pendingClauses: [String] = []
    private var activeUtteranceID: ObjectIdentifier?

    private(set) var isSpeaking: Bool = false
    private(set) var currentClause: String?

    var voiceProvider: () -> AVSpeechSynthesisVoice? = { NaturalVoiceSelector.bestChineseVoice() }
    var rateOverride: Float?
    var pitchOverride: Float?
    var onSpeakingChanged: ((Bool) -> Void)?
    var onClauseStarted: ((String) -> Void)?

    init(synthesizer: AVSpeechSynthesizer = AVSpeechSynthesizer()) {
        self.synthesizer = synthesizer
        super.init()
        self.synthesizer.delegate = self
    }

    /// Splits a reply into natural Chinese/English clauses with a short first clause for low TTS start latency.
    nonisolated static func split(
        _ text: String,
        maxFirstClauseLength: Int = 24,
        maxClauseLength: Int = 52
    ) -> [String] {
        let clean = sanitizeForSpeech(text)
        guard !clean.isEmpty else { return [] }

        let sentences = splitSentences(clean)
        var clauses: [String] = []

        for sentence in sentences {
            let targetMax = clauses.isEmpty ? maxFirstClauseLength : maxClauseLength
            if sentence.count <= targetMax {
                clauses.append(sentence)
            } else {
                let parts = splitLongSentence(sentence, firstMax: targetMax, subsequentMax: maxClauseLength)
                clauses.append(contentsOf: parts)
            }
        }

        return mergeTinyFragments(clauses)
    }

    /// Removes lightweight markdown formatting symbols that sound awkward when read aloud.
    nonisolated static func sanitizeForSpeech(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "**", with: "")
        s = s.replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: "`", with: "")
        let lines = s.components(separatedBy: "\n").map { rawLine -> String in
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            for prefix in ["- ", "• ", "* "] {
                if line.hasPrefix(prefix) {
                    line = String(line.dropFirst(prefix.count))
                    break
                }
            }
            return line
        }.filter { !$0.isEmpty }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func enqueue(_ text: String, interrupt: Bool = true) {
        let clauses = Self.split(text)
        guard !clauses.isEmpty else {
            if interrupt { stop() }
            return
        }
        if interrupt {
            stop()
        }
        pendingClauses.append(contentsOf: clauses)
        if activeUtteranceID == nil {
            speakNext(isFirstInBurst: true)
        }
    }

    func stop() {
        pendingClauses.removeAll()
        activeUtteranceID = nil
        currentClause = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if isSpeaking {
            isSpeaking = false
            onSpeakingChanged?(false)
        }
    }

    private func speakNext(isFirstInBurst: Bool) {
        guard !pendingClauses.isEmpty else {
            activeUtteranceID = nil
            currentClause = nil
            if isSpeaking {
                isSpeaking = false
                onSpeakingChanged?(false)
            }
            return
        }

        let clause = pendingClauses.removeFirst()
        let voice = voiceProvider()
        let utterance = AVSpeechUtterance(string: clause)
        utterance.voice = voice
        utterance.rate = rateOverride ?? NaturalVoiceSelector.tunedRate(for: voice)
        utterance.pitchMultiplier = pitchOverride ?? NaturalVoiceSelector.tunedPitch(for: voice)
        utterance.preUtteranceDelay = isFirstInBurst ? 0.0 : 0.04
        utterance.postUtteranceDelay = pendingClauses.isEmpty ? 0.0 : 0.03

        activeUtteranceID = ObjectIdentifier(utterance)
        currentClause = clause
        if !isSpeaking {
            isSpeaking = true
            onSpeakingChanged?(true)
        }
        onClauseStarted?(clause)
        synthesizer.speak(utterance)
    }

    private func handleUtteranceEnded(_ id: ObjectIdentifier, cancelled: Bool) {
        guard activeUtteranceID == id else { return }
        activeUtteranceID = nil
        if cancelled {
            pendingClauses.removeAll()
            currentClause = nil
            if isSpeaking {
                isSpeaking = false
                onSpeakingChanged?(false)
            }
            return
        }
        speakNext(isFirstInBurst: false)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleUtteranceEnded(id, cancelled: false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleUtteranceEnded(id, cancelled: true)
        }
    }

    // MARK: Clause Splitting Helpers

    private nonisolated static let strongStops: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "\n"]
    private nonisolated static let softPauses: Set<Character> = ["，", ",", "、", "：", ":"]
    private nonisolated static let closingWrappers: Set<Character> = ["”", "’", "\"", "'", "）", ")", "」", "』", "》"]

    private nonisolated static func splitSentences(_ text: String) -> [String] {
        let chars = Array(text)
        var result: [String] = []
        var buffer = ""
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if c == "\n" {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                buffer = ""
                i += 1
                continue
            }

            buffer.append(c)

            let isAsciiPeriodSentenceEnd: Bool = {
                guard c == "." else { return false }
                let prevIsDigitOrLetter = i > 0 && (chars[i - 1].isNumber || chars[i - 1].isASCII && chars[i - 1].isLetter)
                let nextChar: Character? = i + 1 < chars.count ? chars[i + 1] : nil
                if let next = nextChar, (next.isNumber || (next.isASCII && next.isLetter)) {
                    // Preserve decimals (3.14) and domains (apple.com).
                    return false
                }
                return nextChar == nil || nextChar == " " || nextChar == "\n" || !prevIsDigitOrLetter
            }()

            if strongStops.contains(c) || isAsciiPeriodSentenceEnd {
                // Attach trailing closing quotes/parentheses to the current sentence.
                while i + 1 < chars.count && closingWrappers.contains(chars[i + 1]) {
                    i += 1
                    buffer.append(chars[i])
                }
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                buffer = ""
            }
            i += 1
        }

        let remainder = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty {
            result.append(remainder)
        }
        return result
    }

    private nonisolated static func splitLongSentence(_ sentence: String, firstMax: Int, subsequentMax: Int) -> [String] {
        var remaining = sentence
        var chunks: [String] = []
        var limit = firstMax

        while remaining.count > limit {
            let chars = Array(remaining)
            let minSplit = min(6, max(2, limit / 3))
            let searchLimit = min(chars.count - 1, limit + 8)

            var splitIndex: Int?
            // Prefer a soft pause inside [minSplit...limit] for fast first-clause delivery,
            // or shortly after limit if none exists earlier.
            for idx in minSplit..<min(chars.count, limit) where softPauses.contains(chars[idx]) {
                splitIndex = idx + 1
                if chunks.isEmpty { break } // Earliest natural pause for the first clause -> lowest latency.
            }
            if splitIndex == nil {
                for idx in limit..<searchLimit where softPauses.contains(chars[idx]) {
                    splitIndex = idx + 1
                    break
                }
            }
            if splitIndex == nil {
                // Fall back to space boundary for English text.
                for idx in stride(from: min(chars.count - 1, limit), through: minSplit, by: -1) where chars[idx] == " " {
                    splitIndex = idx + 1
                    break
                }
            }

            let cut = splitIndex ?? limit
            let head = String(chars[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(chars[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty {
                chunks.append(head)
            }
            remaining = tail
            limit = subsequentMax
        }

        let finalChunk = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalChunk.isEmpty {
            chunks.append(finalChunk)
        }
        return chunks
    }

    private nonisolated static func mergeTinyFragments(_ clauses: [String]) -> [String] {
        var merged: [String] = []
        for clause in clauses {
            let trimmed = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let letterOrNumberCount = trimmed.filter { $0.isLetter || $0.isNumber }.count
            if letterOrNumberCount == 0 {
                if !merged.isEmpty {
                    merged[merged.count - 1] += trimmed
                }
                continue
            }
            if letterOrNumberCount <= 2, let last = merged.last, last.count <= 46 {
                merged[merged.count - 1] = last + trimmed
            } else {
                merged.append(trimmed)
            }
        }
        return merged
    }
}

// MARK: - Barge-In Gate (Natural Mid-Sentence TTS Interruption)

final class BargeInGate {
    struct Config {
        /// Direct energy threshold (0...1, matching Sample.energy / VoiceMeter level).
        var energyThreshold: Double = 0.55
        /// Required sustained duration (seconds) above threshold before triggering barge-in.
        var sustainedDuration: Double = 0.14
        /// Minimum SNR above ambient noise floor for RMS/SNR-based barge-in.
        var minSNR: Double = 5.5
        /// Minimum RMS amplitude for close-range user speech over speaker bleed.
        var minRMS: Double = 0.032
        /// Required RMS multiplier above observed TTS speaker bleed baseline.
        var rmsRatioAboveTTS: Double = 1.65
        /// Energy margin required above observed TTS speaker bleed baseline.
        var energyMarginAboveTTS: Double = 0.14
        /// Brief onset grace window after TTS begins to let speaker baseline stabilize.
        var initialGrace: Double = 0.16
        /// Minimum interval between consecutive barge-in triggers.
        var cooldown: Double = 0.35

        static let `default` = Config()
    }

    private struct ChannelState {
        var sustainedSince: Double?
        var energyBaseline: Double = 0
        var rmsBaseline: Double = 0

        mutating func reset() {
            sustainedSince = nil
            energyBaseline = 0
            rmsBaseline = 0
        }

        mutating func updateBaseline(energy: Double, rms: Double) {
            // Asymmetric EMA (slow attack, faster decay) + ceiling prevents onset spikes
            // from poisoning the TTS bleed baseline and blocking genuine close-range speech.
            if energy > 0 {
                let clamped = min(energy, 0.45)
                if energyBaseline == 0 {
                    energyBaseline = clamped
                } else {
                    let alpha = clamped < energyBaseline ? 0.35 : 0.12
                    energyBaseline = (1 - alpha) * energyBaseline + alpha * clamped
                }
            }
            if rms > 0 {
                let clamped = min(rms, 0.04)
                if rmsBaseline == 0 {
                    rmsBaseline = clamped
                } else {
                    let alpha = clamped < rmsBaseline ? 0.35 : 0.12
                    rmsBaseline = (1 - alpha) * rmsBaseline + alpha * clamped
                }
            }
        }
    }

    var config: Config
    var onBargeIn: (() -> Void)?

    private var ttsActive: Bool = false
    private var ttsStartedAt: Double = 0
    private var lastTriggerAt: Double = -10
    /// Separate state per input scale so 20ms `VoiceMeter` updates never reset 65ms `Sample`
    /// sustained windows (or mix incompatible energy scales).
    private var meterState = ChannelState()
    private var sampleState = ChannelState()

    init(config: Config = .default, onBargeIn: (() -> Void)? = nil) {
        self.config = config
        self.onBargeIn = onBargeIn
    }

    /// Notify the gate whenever TTS starts or stops speaking.
    func setSpeaking(_ speaking: Bool, at timestamp: Double = now()) {
        if speaking == ttsActive { return }
        ttsActive = speaking
        ttsStartedAt = speaking ? timestamp : 0
        meterState.reset()
        sampleState.reset()
    }

    func reset() {
        ttsActive = false
        ttsStartedAt = 0
        meterState.reset()
        sampleState.reset()
    }

    /// Evaluates a live `Sample` while TTS is speaking. Returns `true` and invokes `stopTTS` (plus `onBargeIn`)
    /// when close-range user speech is sustained long enough to interrupt TTS naturally.
    @discardableResult
    func shouldBargeIn(
        sample: Sample,
        isSpeaking: Bool = true,
        at timestamp: Double = now(),
        stopTTS: (() -> Void)? = nil
    ) -> Bool {
        if !isSpeaking {
            if ttsActive { setSpeaking(false, at: timestamp) }
            return false
        }
        if !ttsActive {
            setSpeaking(true, at: timestamp)
        }
        guard timestamp - lastTriggerAt >= config.cooldown else { return false }

        // Explicit close-range stop/cancel command cuts off TTS immediately.
        if sample.cancelled && sample.snr >= 3.2 && sample.energy >= 0.35 {
            return fire(at: timestamp, stopTTS: stopTTS)
        }

        if evaluateLevels(
            energy: sample.energy,
            rms: sample.peakRMS,
            snr: sample.snr,
            state: &sampleState,
            at: timestamp
        ) {
            return fire(at: timestamp, stopTTS: stopTTS)
        }
        return false
    }

    /// Evaluates high-frequency meter energy (~20ms cadence from VoiceMeter) while TTS is speaking.
    @discardableResult
    func shouldBargeIn(
        energy: Double,
        rms: Double = 0,
        snr: Double = 0,
        isSpeaking: Bool = true,
        at timestamp: Double = now(),
        stopTTS: (() -> Void)? = nil
    ) -> Bool {
        if !isSpeaking {
            if ttsActive { setSpeaking(false, at: timestamp) }
            return false
        }
        if !ttsActive {
            setSpeaking(true, at: timestamp)
        }
        guard timestamp - lastTriggerAt >= config.cooldown else { return false }

        if evaluateLevels(
            energy: energy,
            rms: rms,
            snr: snr,
            state: &meterState,
            at: timestamp
        ) {
            return fire(at: timestamp, stopTTS: stopTTS)
        }
        return false
    }

    private func evaluateLevels(
        energy: Double,
        rms: Double,
        snr: Double,
        state: inout ChannelState,
        at timestamp: Double
    ) -> Bool {
        let elapsedSinceStart = timestamp - ttsStartedAt

        // Calibrate baseline during initial TTS onset before allowing barge-in.
        if elapsedSinceStart < config.initialGrace {
            state.updateBaseline(energy: energy, rms: rms)
            state.sustainedSince = nil
            return false
        }

        let effectiveEnergyFloor = min(0.78, max(config.energyThreshold, state.energyBaseline + config.energyMarginAboveTTS))
        let strongEnergy = energy > effectiveEnergyFloor || energy > 0.78

        let effectiveRMSFloor = max(config.minRMS, state.rmsBaseline * config.rmsRatioAboveTTS)
        let strongRMSAndSNR = rms > effectiveRMSFloor && snr >= config.minSNR

        if strongEnergy || strongRMSAndSNR {
            if let start = state.sustainedSince {
                if timestamp - start >= config.sustainedDuration {
                    return true
                }
            } else {
                state.sustainedSince = timestamp
            }
            return false
        }

        // Not a barge-in frame: gently track the ambient + TTS speaker bleed baseline.
        state.sustainedSince = nil
        state.updateBaseline(energy: energy, rms: rms)
        return false
    }

    private func fire(at timestamp: Double, stopTTS: (() -> Void)?) -> Bool {
        lastTriggerAt = timestamp
        ttsActive = false
        meterState.sustainedSince = nil
        sampleState.sustainedSince = nil
        stopTTS?()
        onBargeIn?()
        return true
    }
}
