import ApplicationServices
import Darwin
import Foundation

// MARK: - Six-Clock Monotonic Latency Telemetry

/// Records monotonic timestamps across the six latency stages of a Groudig action
/// ("Six Clocks" model: observation, inference, dispatch, appResponse, feedback, total)
/// and serializes them to append-only JSONL for offline percentile replay.
struct ActionClock: Codable, Equatable, Sendable {
    enum Source: String, Codable, CaseIterable, Equatable, Sendable {
        case early
        case late
        case resend
        case direct
        case instant
    }

    var turn: Int
    var command: String
    var source: Source
    var earlyRequests: Int
    var resends: Int

    var frameAt: Double?
    var requestAt: Double?
    var firstTokenAt: Double?
    var decisionDoneAt: Double?
    var dispatchedAt: Double?
    var appResponseAt: Double?
    var feedbackAt: Double?

    init(
        turn: Int = 0,
        command: String = "",
        source: Source = .direct,
        earlyRequests: Int = 0,
        resends: Int = 0,
        frameAt: Double? = nil,
        requestAt: Double? = nil,
        firstTokenAt: Double? = nil,
        decisionDoneAt: Double? = nil,
        dispatchedAt: Double? = nil,
        appResponseAt: Double? = nil,
        feedbackAt: Double? = nil
    ) {
        self.turn = turn
        self.command = command
        self.source = source
        self.earlyRequests = earlyRequests
        self.resends = resends
        self.frameAt = frameAt
        self.requestAt = requestAt
        self.firstTokenAt = firstTokenAt
        self.decisionDoneAt = decisionDoneAt
        self.dispatchedAt = dispatchedAt
        self.appResponseAt = appResponseAt
        self.feedbackAt = feedbackAt
    }

    mutating func markFrame(at timestamp: Double = now()) {
        frameAt = timestamp
    }

    mutating func markRequest(at timestamp: Double = now()) {
        requestAt = timestamp
    }

    mutating func markFirstToken(at timestamp: Double = now()) {
        if firstTokenAt == nil {
            firstTokenAt = timestamp
        }
    }

    mutating func markDecisionDone(at timestamp: Double = now()) {
        decisionDoneAt = timestamp
    }

    mutating func markDispatched(at timestamp: Double = now()) {
        dispatchedAt = timestamp
    }

    mutating func markAppResponse(at timestamp: Double = now()) {
        appResponseAt = timestamp
    }

    mutating func markFeedback(at timestamp: Double = now()) {
        feedbackAt = timestamp
    }

    private static func deltaMs(from start: Double?, to end: Double?) -> Double? {
        guard let start, let end, start.isFinite, end.isFinite else { return nil }
        let raw = max(0.0, (end - start) * 1000.0)
        return (raw * 100.0).rounded() / 100.0
    }

    /// Stage 1: Frame capture / observation to model request start.
    var observationMs: Double? {
        Self.deltaMs(from: frameAt, to: requestAt)
    }

    /// Time from model request start to first streamed token.
    var firstTokenMs: Double? {
        Self.deltaMs(from: requestAt, to: firstTokenAt)
    }

    /// Stage 2: Model request start to decision completion.
    var inferenceMs: Double? {
        Self.deltaMs(from: requestAt, to: decisionDoneAt)
    }

    /// Stage 3: Decision completion to OS action dispatch
    /// (falls back to `frameAt` for local instant actions without model inference).
    var dispatchMs: Double? {
        if let decisionDoneAt {
            return Self.deltaMs(from: decisionDoneAt, to: dispatchedAt)
        }
        if requestAt == nil {
            return Self.deltaMs(from: frameAt, to: dispatchedAt)
        }
        return nil
    }

    /// Stage 4: OS action dispatch to observable app response.
    var appResponseMs: Double? {
        Self.deltaMs(from: dispatchedAt, to: appResponseAt)
    }

    /// Stage 5: App response to user-facing feedback completion.
    var feedbackMs: Double? {
        Self.deltaMs(from: appResponseAt, to: feedbackAt)
    }

    /// Stage 6: End-to-end span from earliest recorded timestamp to latest recorded timestamp.
    var totalMs: Double? {
        let points = [frameAt, requestAt, firstTokenAt, decisionDoneAt, dispatchedAt, appResponseAt, feedbackAt]
            .compactMap { value -> Double? in
                guard let value, value.isFinite else { return nil }
                return value
            }
        guard points.count >= 2, let earliest = points.min(), let latest = points.max() else { return nil }
        return Self.deltaMs(from: earliest, to: latest)
    }

    func record(recordedAt: String = LatencyTimestamp.iso8601Now()) -> ActionClockRecord {
        ActionClockRecord(
            recordedAt: recordedAt,
            turn: turn,
            command: command,
            source: source,
            earlyRequests: earlyRequests,
            resends: resends,
            frameAt: Self.finite(frameAt),
            requestAt: Self.finite(requestAt),
            firstTokenAt: Self.finite(firstTokenAt),
            decisionDoneAt: Self.finite(decisionDoneAt),
            dispatchedAt: Self.finite(dispatchedAt),
            appResponseAt: Self.finite(appResponseAt),
            feedbackAt: Self.finite(feedbackAt),
            observationMs: observationMs,
            firstTokenMs: firstTokenMs,
            inferenceMs: inferenceMs,
            dispatchMs: dispatchMs,
            appResponseMs: appResponseMs,
            feedbackMs: feedbackMs,
            totalMs: totalMs
        )
    }

    func jsonLine(recordedAt: String = LatencyTimestamp.iso8601Now()) throws -> String {
        try record(recordedAt: recordedAt).jsonLine()
    }

    /// Default persistent JSONL log path: `~/Library/Logs/Groudig/clocks.jsonl`.
    static var defaultLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Groudig/clocks.jsonl")
    }

    /// Appends this clock as a single atomic JSONL line to `url` (no-op when `url` is `nil`).
    func append(to url: URL? = ActionClock.defaultLogURL, recordedAt: String = LatencyTimestamp.iso8601Now()) throws {
        guard let url else { return }
        let line = try jsonLine(recordedAt: recordedAt)
        try ActionClockLog.appendLine(line, to: url)
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }
}

/// Wire / JSONL schema for one recorded `ActionClock` entry, containing both raw monotonic
/// timestamps and derived millisecond stage metrics.
struct ActionClockRecord: Codable, Equatable, Sendable {
    var recordedAt: String?
    var turn: Int
    var command: String
    var source: ActionClock.Source
    var earlyRequests: Int
    var resends: Int

    var frameAt: Double?
    var requestAt: Double?
    var firstTokenAt: Double?
    var decisionDoneAt: Double?
    var dispatchedAt: Double?
    var appResponseAt: Double?
    var feedbackAt: Double?

    var observationMs: Double?
    var firstTokenMs: Double?
    var inferenceMs: Double?
    var dispatchMs: Double?
    var appResponseMs: Double?
    var feedbackMs: Double?
    var totalMs: Double?

    init(
        recordedAt: String? = nil,
        turn: Int = 0,
        command: String = "",
        source: ActionClock.Source = .direct,
        earlyRequests: Int = 0,
        resends: Int = 0,
        frameAt: Double? = nil,
        requestAt: Double? = nil,
        firstTokenAt: Double? = nil,
        decisionDoneAt: Double? = nil,
        dispatchedAt: Double? = nil,
        appResponseAt: Double? = nil,
        feedbackAt: Double? = nil,
        observationMs: Double? = nil,
        firstTokenMs: Double? = nil,
        inferenceMs: Double? = nil,
        dispatchMs: Double? = nil,
        appResponseMs: Double? = nil,
        feedbackMs: Double? = nil,
        totalMs: Double? = nil
    ) {
        self.recordedAt = recordedAt
        self.turn = turn
        self.command = command
        self.source = source
        self.earlyRequests = earlyRequests
        self.resends = resends
        self.frameAt = frameAt
        self.requestAt = requestAt
        self.firstTokenAt = firstTokenAt
        self.decisionDoneAt = decisionDoneAt
        self.dispatchedAt = dispatchedAt
        self.appResponseAt = appResponseAt
        self.feedbackAt = feedbackAt
        self.observationMs = observationMs
        self.firstTokenMs = firstTokenMs
        self.inferenceMs = inferenceMs
        self.dispatchMs = dispatchMs
        self.appResponseMs = appResponseMs
        self.feedbackMs = feedbackMs
        self.totalMs = totalMs
    }

    enum CodingKeys: String, CodingKey {
        case recordedAt, turn, command, source, earlyRequests, resends
        case frameAt, requestAt, firstTokenAt, decisionDoneAt, dispatchedAt, appResponseAt, feedbackAt
        case observationMs, firstTokenMs, inferenceMs, dispatchMs, appResponseMs, feedbackMs, totalMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        recordedAt = try c.decodeIfPresent(String.self, forKey: .recordedAt)
        turn = try c.decodeIfPresent(Int.self, forKey: .turn) ?? 0
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        source = try c.decodeIfPresent(ActionClock.Source.self, forKey: .source) ?? .direct
        earlyRequests = try c.decodeIfPresent(Int.self, forKey: .earlyRequests) ?? 0
        resends = try c.decodeIfPresent(Int.self, forKey: .resends) ?? 0

        frameAt = try c.decodeIfPresent(Double.self, forKey: .frameAt)
        requestAt = try c.decodeIfPresent(Double.self, forKey: .requestAt)
        firstTokenAt = try c.decodeIfPresent(Double.self, forKey: .firstTokenAt)
        decisionDoneAt = try c.decodeIfPresent(Double.self, forKey: .decisionDoneAt)
        dispatchedAt = try c.decodeIfPresent(Double.self, forKey: .dispatchedAt)
        appResponseAt = try c.decodeIfPresent(Double.self, forKey: .appResponseAt)
        feedbackAt = try c.decodeIfPresent(Double.self, forKey: .feedbackAt)

        let derived = ActionClock(
            turn: turn,
            command: command,
            source: source,
            earlyRequests: earlyRequests,
            resends: resends,
            frameAt: frameAt,
            requestAt: requestAt,
            firstTokenAt: firstTokenAt,
            decisionDoneAt: decisionDoneAt,
            dispatchedAt: dispatchedAt,
            appResponseAt: appResponseAt,
            feedbackAt: feedbackAt
        )
        observationMs = try c.decodeIfPresent(Double.self, forKey: .observationMs) ?? derived.observationMs
        firstTokenMs = try c.decodeIfPresent(Double.self, forKey: .firstTokenMs) ?? derived.firstTokenMs
        inferenceMs = try c.decodeIfPresent(Double.self, forKey: .inferenceMs) ?? derived.inferenceMs
        dispatchMs = try c.decodeIfPresent(Double.self, forKey: .dispatchMs) ?? derived.dispatchMs
        appResponseMs = try c.decodeIfPresent(Double.self, forKey: .appResponseMs) ?? derived.appResponseMs
        feedbackMs = try c.decodeIfPresent(Double.self, forKey: .feedbackMs) ?? derived.feedbackMs
        totalMs = try c.decodeIfPresent(Double.self, forKey: .totalMs) ?? derived.totalMs
    }

    func jsonLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard let text = String(data: data, encoding: .utf8) else {
            throw Problem("时钟日志 JSON 编码失败")
        }
        return text
    }
}

/// Thread-safe, append-only JSONL sink for `ActionClock`.
/// Passing `url: nil` or `enabled: false` disables disk I/O (ideal for unit tests).
final class ActionClockLog: @unchecked Sendable {
    static let shared = ActionClockLog(url: defaultConfiguredURL())

    private let lock = NSLock()
    private var _url: URL?
    private var _enabled: Bool

    init(url: URL? = ActionClock.defaultLogURL, enabled: Bool = true) {
        self._url = url
        self._enabled = enabled && (url != nil)
    }

    static func defaultConfiguredURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let raw = environment["GROUDIG_CLOCK_LOG"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let lower = raw.lowercased()
            if lower == "0" || lower == "off" || lower == "none" || lower == "false" {
                return nil
            }
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        return ActionClock.defaultLogURL
    }

    var url: URL? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _url
        }
        set {
            lock.lock()
            _url = newValue
            _enabled = (newValue != nil)
            lock.unlock()
        }
    }

    var enabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _enabled && _url != nil
        }
        set {
            lock.lock()
            _enabled = newValue && (_url != nil)
            lock.unlock()
        }
    }

    func configure(url: URL?, enabled: Bool = true) {
        lock.lock()
        _url = url
        _enabled = enabled && (url != nil)
        lock.unlock()
    }

    func append(_ clock: ActionClock, recordedAt: String = LatencyTimestamp.iso8601Now()) throws {
        let targetURL: URL?
        lock.lock()
        targetURL = _enabled ? _url : nil
        lock.unlock()
        guard let targetURL else { return }
        let line = try clock.jsonLine(recordedAt: recordedAt)
        lock.lock()
        defer { lock.unlock() }
        try Self.appendLine(line, to: targetURL)
    }

    /// Best-effort non-throwing recorder for production hot paths.
    @discardableResult
    func record(_ clock: ActionClock, recordedAt: String = LatencyTimestamp.iso8601Now()) -> Bool {
        do {
            try append(clock, recordedAt: recordedAt)
            return true
        } catch {
            return false
        }
    }

    /// Writes a single JSONL line atomically via POSIX `O_APPEND`.
    static func appendLine(_ line: String, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var payload = Data(line.utf8)
        payload.append(0x0A) // '\n'

        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            throw Problem("无法写入时钟日志（\(url.path)，errno=\(errno)）")
        }
        defer { _ = Darwin.close(fd) }

        try payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw Problem("写入时钟日志失败（\(url.path)，errno=\(errno)）")
                }
                written += n
            }
        }
    }
}

private enum LatencyTimestamp {
    private static let lock = NSLock()
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func iso8601Now(_ date: Date = Date()) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

// MARK: - ClockReplay (JSONL Parser & Percentile Summary)

struct ClockMetricStats: Equatable, Sendable {
    let name: String
    let label: String
    let count: Int
    let p50Ms: Double?
    let p95Ms: Double?
    let maxMs: Double?
}

struct ClockReplaySummary: Equatable, Sendable {
    let totalCount: Int
    let skippedLines: Int
    let sourceCounts: [ActionClock.Source: Int]
    let metrics: [ClockMetricStats]

    func stats(for name: String) -> ClockMetricStats? {
        metrics.first { $0.name == name }
    }
}

enum ClockReplay {
    /// Upper bound on any single latency sample (24 hours in ms) so corrupted values
    /// such as `1e308` or negative numbers do not distort percentiles or table formatting.
    static let maxValidLatencyMs: Double = 86_400_000.0

    static func parseLines(_ content: String) -> (records: [ActionClockRecord], skipped: Int) {
        parseData(Data(content.utf8))
    }

    static func parseData(_ rawData: Data) -> (records: [ActionClockRecord], skipped: Int) {
        let decoder = JSONDecoder()
        var records: [ActionClockRecord] = []
        var skipped = 0

        let bytes = [UInt8](rawData)
        var lineStart = 0
        let count = bytes.count

        func processSlice(_ slice: ArraySlice<UInt8>) {
            // Trim ASCII whitespace (\r, space, tab) on both ends before checking emptiness.
            var start = slice.startIndex
            var end = slice.endIndex
            while start < end && (bytes[start] == 0x20 || bytes[start] == 0x09 || bytes[start] == 0x0D) {
                start += 1
            }
            while end > start && (bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09 || bytes[end - 1] == 0x0D) {
                end -= 1
            }
            guard start < end else { return }

            let lineData = Data(bytes[start..<end])
            // Reject invalid UTF-8 lines individually so one corrupt line never aborts the whole file.
            guard let text = String(data: lineData, encoding: .utf8) else {
                skipped += 1
                return
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard let utf8 = trimmed.data(using: .utf8),
                  let record = try? decoder.decode(ActionClockRecord.self, from: utf8) else {
                skipped += 1
                return
            }
            records.append(record)
        }

        for i in 0..<count {
            if bytes[i] == 0x0A { // '\n'
                processSlice(bytes[lineStart..<i])
                lineStart = i + 1
            }
        }
        if lineStart < count {
            processSlice(bytes[lineStart..<count])
        }

        return (records, skipped)
    }

    static func parseFile(at url: URL) throws -> (records: [ActionClockRecord], skipped: Int) {
        let data = try Data(contentsOf: url)
        return parseData(data)
    }

    /// Nearest-rank percentile over an already-sorted non-empty array (`p` in `0...1`).
    static func percentile(_ sortedValues: [Double], _ p: Double) -> Double? {
        guard !sortedValues.isEmpty else { return nil }
        let clamped = min(1.0, max(0.0, p))
        if clamped <= 0.0 { return sortedValues[0] }
        if clamped >= 1.0 { return sortedValues[sortedValues.count - 1] }
        let rank = Int(ceil(clamped * Double(sortedValues.count))) - 1
        let idx = min(sortedValues.count - 1, max(0, rank))
        return sortedValues[idx]
    }

    static func summarize(_ records: [ActionClockRecord], skippedLines: Int = 0) -> ClockReplaySummary {
        var sourceCounts: [ActionClock.Source: Int] = [:]
        for record in records {
            sourceCounts[record.source, default: 0] += 1
        }

        func makeStats(name: String, label: String, extractor: (ActionClockRecord) -> Double?) -> ClockMetricStats {
            let values = records.compactMap(extractor)
                .filter { $0.isFinite && $0 >= 0.0 && $0 <= maxValidLatencyMs }
                .sorted()
            return ClockMetricStats(
                name: name,
                label: label,
                count: values.count,
                p50Ms: percentile(values, 0.50),
                p95Ms: percentile(values, 0.95),
                maxMs: values.last
            )
        }

        var metrics: [ClockMetricStats] = [
            makeStats(name: "observation", label: "observation (观察)", extractor: \.observationMs),
            makeStats(name: "inference", label: "inference (推理)", extractor: \.inferenceMs),
            makeStats(name: "dispatch", label: "dispatch (派发)", extractor: \.dispatchMs),
            makeStats(name: "appResponse", label: "appResponse (响应)", extractor: \.appResponseMs),
            makeStats(name: "feedback", label: "feedback (反馈)", extractor: \.feedbackMs),
            makeStats(name: "total", label: "total (端到端)", extractor: \.totalMs)
        ]

        let firstToken = makeStats(name: "firstToken", label: "firstToken (首字)", extractor: \.firstTokenMs)
        if firstToken.count > 0 {
            metrics.insert(firstToken, at: 1)
        }

        return ClockReplaySummary(
            totalCount: records.count,
            skippedLines: skippedLines,
            sourceCounts: sourceCounts,
            metrics: metrics
        )
    }

    static func summarize(jsonl content: String) -> ClockReplaySummary {
        let parsed = parseLines(content)
        return summarize(parsed.records, skippedLines: parsed.skipped)
    }

    static func summarizeFile(at url: URL) throws -> ClockReplaySummary {
        let parsed = try parseFile(at: url)
        return summarize(parsed.records, skippedLines: parsed.skipped)
    }

    static func format(_ summary: ClockReplaySummary, sourcePath: String? = nil) -> String {
        var lines: [String] = []
        lines.append("Groudig 六时钟延迟回放（ClockReplay）")
        if let sourcePath, !sourcePath.isEmpty {
            lines.append("日志路径：\(sourcePath)")
        }

        if summary.skippedLines > 0 {
            lines.append("样本总数：\(summary.totalCount)（跳过无效行：\(summary.skippedLines)）")
        } else {
            lines.append("样本总数：\(summary.totalCount)")
        }

        if summary.totalCount == 0 {
            lines.append("暂无有效的时钟记录。")
            return lines.joined(separator: "\n")
        }

        let orderedSources = ActionClock.Source.allCases.compactMap { src -> String? in
            guard let c = summary.sourceCounts[src], c > 0 else { return nil }
            return "\(src.rawValue)=\(c)"
        }
        if !orderedSources.isEmpty {
            lines.append("来源分布：" + orderedSources.joined(separator: ", "))
        }

        lines.append("")
        lines.append(formatRow("Clock", "Count", "p50 (ms)", "p95 (ms)", "max (ms)"))
        lines.append(String(repeating: "-", count: 54))
        for item in summary.metrics {
            lines.append(formatRow(
                item.name,
                String(item.count),
                formatMs(item.p50Ms),
                formatMs(item.p95Ms),
                formatMs(item.maxMs)
            ))
        }
        return lines.joined(separator: "\n")
    }

    private static func formatMs(_ value: Double?) -> String {
        guard let value else { return "-" }
        return String(format: "%.1f", value)
    }

    private static func formatRow(_ c1: String, _ c2: String, _ c3: String, _ c4: String, _ c5: String) -> String {
        func padRight(_ s: String, _ width: Int) -> String {
            s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
        }
        func padLeft(_ s: String, _ width: Int) -> String {
            s.count >= width ? s : String(repeating: " ", count: width - s.count) + s
        }
        return "\(padRight(c1, 14)) \(padLeft(c2, 6)) \(padLeft(c3, 10)) \(padLeft(c4, 10)) \(padLeft(c5, 10))"
    }
}

// MARK: - GroudigDoctor (Permission & Resource Diagnostics)

struct DoctorItem: Codable, Equatable, Sendable {
    let name: String
    let ok: Bool
    let detail: String
    let settingsPath: String?

    init(name: String, ok: Bool, detail: String, settingsPath: String? = nil) {
        self.name = name
        self.ok = ok
        self.detail = detail
        self.settingsPath = settingsPath
    }
}

struct DoctorReport: Codable, Equatable, Sendable {
    let items: [DoctorItem]

    var allPassed: Bool {
        items.allSatisfy(\.ok)
    }

    var passedItems: [DoctorItem] {
        items.filter(\.ok)
    }

    var failedItems: [DoctorItem] {
        items.filter { !$0.ok }
    }

    var summary: String {
        if allPassed {
            return "全部 \(items.count) 项检查通过，Groudig 已就绪。"
        }
        return "通过 \(passedItems.count)/\(items.count) 项，有 \(failedItems.count) 项需要处理。"
    }

    func formatted() -> String {
        GroudigDoctor.format(self)
    }

    func dictionaryRepresentation() -> [String: Any] {
        [
            "ok": allPassed,
            "summary": summary,
            "passedCount": passedItems.count,
            "failedCount": failedItems.count,
            "items": items.map { item -> [String: Any] in
                var entry: [String: Any] = [
                    "name": item.name,
                    "ok": item.ok,
                    "detail": item.detail
                ]
                if let path = item.settingsPath {
                    entry["settingsPath"] = path
                }
                return entry
            }
        ]
    }
}

enum GroudigDoctor {
    static let accessibilitySettingsPath = "系统设置 → 隐私与安全性 → 辅助功能"
    static let screenRecordingSettingsPath = "系统设置 → 隐私与安全性 → 录屏与系统录音"
    static let inputMonitoringSettingsPath = "系统设置 → 隐私与安全性 → 输入监控"

    /// Injectable environment probe so `GroudigDoctor.run(probe:)` is 100% deterministic in tests.
    struct Probe: Sendable {
        var accessibilityGranted: @Sendable () -> Bool
        var screenRecordingGranted: @Sendable () -> Bool
        var inputMonitoringGranted: @Sendable () -> Bool
        var agyExecutableURL: URL
        var voskModelURL: URL?
        var whisperModelURL: URL?
        var whisperModelDescription: String?
        var fileExists: @Sendable (String) -> Bool
        var isExecutable: @Sendable (String) -> Bool

        init(
            accessibilityGranted: @escaping @Sendable () -> Bool,
            screenRecordingGranted: @escaping @Sendable () -> Bool,
            inputMonitoringGranted: @escaping @Sendable () -> Bool,
            agyExecutableURL: URL,
            voskModelURL: URL?,
            whisperModelURL: URL?,
            whisperModelDescription: String? = nil,
            fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
            isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
        ) {
            self.accessibilityGranted = accessibilityGranted
            self.screenRecordingGranted = screenRecordingGranted
            self.inputMonitoringGranted = inputMonitoringGranted
            self.agyExecutableURL = agyExecutableURL
            self.voskModelURL = voskModelURL
            self.whisperModelURL = whisperModelURL
            self.whisperModelDescription = whisperModelDescription
            self.fileExists = fileExists
            self.isExecutable = isExecutable
        }
    }

    static func resolveAgyExecutableURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL {
        let homeURL: URL
        if let envHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envHome.isEmpty {
            homeURL = URL(fileURLWithPath: envHome, isDirectory: true)
        } else {
            homeURL = FileManager.default.homeDirectoryForCurrentUser
        }
        let defaultAgy = homeURL.appendingPathComponent(".local/bin/agy")
        if isExecutable(defaultAgy.path) {
            return defaultAgy
        }
        if let pathEnv = environment["PATH"], !pathEnv.isEmpty {
            for entry in pathEnv.split(separator: ":") {
                let dir = String(entry).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !dir.isEmpty else { continue }
                let expanded = (dir as NSString).expandingTildeInPath
                let candidate = URL(fileURLWithPath: expanded, isDirectory: true).appendingPathComponent("agy")
                if isExecutable(candidate.path) {
                    return candidate
                }
            }
        }
        return defaultAgy
    }

    static func liveProbe(environment: [String: String] = ProcessInfo.processInfo.environment) -> Probe {
        let agyURL = resolveAgyExecutableURL(environment: environment)
        let voskURL = Bundle.main.resourceURL?.appendingPathComponent("model/am/final.mdl")
        let bundledWhisper = WhisperModelCatalog.shared.bundledBaseModelURL()
        let activeWhisper = WhisperModelCatalog.shared.activeModelURL() ?? bundledWhisper
        let whisperDesc = WhisperModelCatalog.shared.activeModelDescription()

        return Probe(
            accessibilityGranted: { AXIsProcessTrusted() },
            screenRecordingGranted: { CGPreflightScreenCaptureAccess() },
            inputMonitoringGranted: { CGPreflightListenEventAccess() },
            agyExecutableURL: agyURL,
            voskModelURL: voskURL,
            whisperModelURL: activeWhisper,
            whisperModelDescription: whisperDesc,
            fileExists: { path in
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return false }
                if isDir.boolValue { return true }
                if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                   let size = attrs[.size] as? NSNumber {
                    return size.int64Value > 0
                }
                return true
            },
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
        )
    }

    static func run(probe: Probe = liveProbe()) -> DoctorReport {
        var items: [DoctorItem] = []

        let axOK = probe.accessibilityGranted()
        items.append(DoctorItem(
            name: "辅助功能权限",
            ok: axOK,
            detail: axOK ? "已授权，可读取控件树并执行点击/键盘操作" : "未授权，无法操控其他应用控件",
            settingsPath: accessibilitySettingsPath
        ))

        let screenOK = probe.screenRecordingGranted()
        items.append(DoctorItem(
            name: "录屏与系统录音权限",
            ok: screenOK,
            detail: screenOK ? "已授权，可捕获前台窗口用于视觉定位" : "未授权，无法截取前台窗口画面",
            settingsPath: screenRecordingSettingsPath
        ))

        let inputOK = probe.inputMonitoringGranted()
        items.append(DoctorItem(
            name: "输入监控权限",
            ok: inputOK,
            detail: inputOK ? "已授权，可响应全局快捷键与双击 Esc 急停" : "未授权，全局快捷键与双击 Esc 急停可能失效",
            settingsPath: inputMonitoringSettingsPath
        ))

        let agyPath = probe.agyExecutableURL.path
        let agyOK = probe.isExecutable(agyPath)
        items.append(DoctorItem(
            name: "AGY CLI (~/.local/bin/agy)",
            ok: agyOK,
            detail: agyOK ? "已就绪（\(agyPath)）" : "未找到可执行文件 \(agyPath)，请安装 agy 并确认已在终端登录",
            settingsPath: nil
        ))

        let voskOK: Bool
        let voskDetail: String
        if let voskURL = probe.voskModelURL, probe.fileExists(voskURL.path) {
            voskOK = true
            voskDetail = "内置模型已就绪（\(voskURL.deletingLastPathComponent().deletingLastPathComponent().path)）"
        } else {
            voskOK = false
            let expected = probe.voskModelURL?.path ?? "Groudig.app/Contents/Resources/model/am/final.mdl"
            voskDetail = "未找到内置离线中文 Vosk 模型（\(expected)），请重新执行 ./build.sh 打包"
        }
        items.append(DoctorItem(
            name: "内置 Vosk 中文语音模型",
            ok: voskOK,
            detail: voskDetail,
            settingsPath: nil
        ))

        let whisperOK: Bool
        let whisperDetail: String
        if let whisperURL = probe.whisperModelURL, probe.fileExists(whisperURL.path) {
            whisperOK = true
            let label = probe.whisperModelDescription.map { "\($0) · " } ?? ""
            whisperDetail = "模型已就绪（\(label)\(whisperURL.path)）"
        } else {
            whisperOK = false
            let expected = probe.whisperModelURL?.path ?? "Groudig.app/Contents/Resources/whisper-base.bin"
            whisperDetail = "未找到本地 Whisper 模型（\(expected)），请重新执行 ./build.sh 打包"
        }
        items.append(DoctorItem(
            name: "本地 Whisper 语音模型",
            ok: whisperOK,
            detail: whisperDetail,
            settingsPath: nil
        ))

        return DoctorReport(items: items)
    }

    static func format(_ report: DoctorReport) -> String {
        var lines: [String] = []
        lines.append("Groudig 环境诊断（Doctor）")
        lines.append(report.summary)

        if !report.passedItems.isEmpty {
            lines.append("")
            lines.append("已通过：")
            for item in report.passedItems {
                lines.append("  [✓] \(item.name) — \(item.detail)")
            }
        }

        if !report.failedItems.isEmpty {
            lines.append("")
            lines.append("待处理：")
            for item in report.failedItems {
                lines.append("  [✗] \(item.name) — \(item.detail)")
                if let settings = item.settingsPath, !settings.isEmpty {
                    lines.append("      前往：\(settings)")
                }
            }
            lines.append("")
            lines.append("提示：在「系统设置」中开启权限后，若系统提示重新打开，请重启 Groudig。")
        }

        return lines.joined(separator: "\n")
    }
}
