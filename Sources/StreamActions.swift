import Foundation

/// Fail-closed line-framing guard for streamed model output.
/// Tracks attempt monotonicity, character offsets, and already-emitted prefixes so
/// stale attempts, duplicate replays, or out-of-order chunks cannot duplicate or
/// corrupt emitted lines. Never emits partial (unterminated) lines during `feed`.
struct StreamGuard {
    static let maxBufferScalars = 262_144
    static let maxPendingChunks = 64
    static let maxTotalFedScalars = 1_048_576

    private struct PendingChunk {
        let offset: Int
        let scalars: [UnicodeScalar]
    }

    private(set) var currentAttempt: Int
    private(set) var diverged: String?
    private(set) var emittedCount: Int = 0

    private var committed: [UnicodeScalar] = []
    private var scalars: [UnicodeScalar] = []
    private var pending: [PendingChunk] = []
    private var pendingScalarCount: Int = 0
    private var totalFedScalars: Int = 0
    private var nextEmitOffset: Int = 0

    init(attempt: Int = 0) {
        self.currentAttempt = attempt
    }

    var isDiverged: Bool { diverged != nil }
    var bufferedLength: Int { scalars.count }
    var hasPendingGap: Bool { !pending.isEmpty }

    var pendingLine: String {
        guard diverged == nil, scalars.count >= max(nextEmitOffset, committed.count) else { return "" }
        let start = max(nextEmitOffset, committed.count)
        guard start < scalars.count else { return "" }
        return Self.makeString(scalars[start..<scalars.count])
    }

    mutating func reset(attempt: Int = 0) {
        currentAttempt = attempt
        diverged = nil
        emittedCount = 0
        committed.removeAll(keepingCapacity: false)
        scalars.removeAll(keepingCapacity: false)
        pending.removeAll(keepingCapacity: false)
        pendingScalarCount = 0
        totalFedScalars = 0
        nextEmitOffset = 0
    }

    /// Feeds a streamed chunk and returns only newly completed, newline-terminated lines.
    /// - Parameters:
    ///   - text: Chunk payload.
    ///   - attempt: Monotonic attempt number; chunks with `attempt < currentAttempt` are ignored.
    ///   - offset: Optional Unicode-scalar offset from the start of the attempt stream.
    ///     When `nil`, appends sequentially at the current contiguous end.
    mutating func feed(_ text: String, attempt: Int = 0, offset: Int? = nil) -> [String] {
        guard diverged == nil else { return [] }
        if attempt < currentAttempt {
            return []
        }
        if attempt > currentAttempt {
            currentAttempt = attempt
            scalars.removeAll(keepingCapacity: true)
            pending.removeAll(keepingCapacity: false)
            pendingScalarCount = 0
            nextEmitOffset = committed.count
        }

        let incoming = Array(text.unicodeScalars)
        let start = offset ?? scalars.count

        guard start >= 0 else {
            failClosed("invalid negative offset \(start)")
            return []
        }
        if incoming.isEmpty {
            return []
        }
        guard start <= Self.maxBufferScalars,
              incoming.count <= Self.maxBufferScalars - start else {
            failClosed("stream buffer limit exceeded")
            return []
        }
        guard incoming.count <= Self.maxTotalFedScalars - totalFedScalars else {
            failClosed("stream total fed scalar budget exceeded")
            return []
        }
        totalFedScalars += incoming.count

        if start <= scalars.count {
            guard mergeContiguous(at: start, incoming) else { return [] }
        } else {
            guard stashOutOfOrder(at: start, incoming) else { return [] }
        }

        while let first = pending.first, first.offset <= scalars.count {
            pending.removeFirst()
            pendingScalarCount -= first.scalars.count
            guard mergeContiguous(at: first.offset, first.scalars) else { return [] }
        }

        return extractCompletedLines()
    }

    /// Flushes a trailing non-newline-terminated line ONLY after the stream has definitively
    /// ended (e.g. ACP `end_turn`). Returns `nil` if diverged, incomplete/gapped, or empty.
    mutating func finish() -> String? {
        guard diverged == nil,
              pending.isEmpty,
              scalars.count >= committed.count else { return nil }

        let start = max(nextEmitOffset, committed.count)
        guard start < scalars.count else { return nil }

        var end = scalars.count
        if end > start, scalars[end - 1] == "\r" {
            end -= 1
        }
        let tail = scalars[start..<end]
        committed.append(contentsOf: scalars[start..<scalars.count])
        nextEmitOffset = scalars.count

        guard !tail.isEmpty else { return nil }
        emittedCount += 1
        return Self.makeString(tail)
    }

    private mutating func failClosed(_ reason: String) {
        diverged = reason
        pending.removeAll(keepingCapacity: false)
        pendingScalarCount = 0
    }

    private mutating func mergeContiguous(at start: Int, _ incoming: [UnicodeScalar]) -> Bool {
        let overlapCount = min(incoming.count, scalars.count - start)
        for i in 0..<overlapCount {
            if scalars[start + i] != incoming[i] {
                failClosed("conflicting overlap at offset \(start + i)")
                return false
            }
        }

        let oldCount = scalars.count
        if start + incoming.count > oldCount {
            let tailStart = oldCount - start
            scalars.append(contentsOf: incoming[tailStart...])
        }

        let verifyEnd = min(scalars.count, committed.count)
        if oldCount < verifyEnd {
            for i in oldCount..<verifyEnd {
                if scalars[i] != committed[i] {
                    failClosed("attempt \(currentAttempt) diverged from emitted prefix at offset \(i)")
                    return false
                }
            }
        }
        return true
    }

    /// Inserts an out-of-order chunk into `pending`, maintaining sorted disjoint intervals,
    /// coalescing overlapping/adjacent ranges, and bounding total buffered scalars.
    private mutating func stashOutOfOrder(at start: Int, _ incoming: [UnicodeScalar]) -> Bool {
        let end = start + incoming.count

        if start < committed.count {
            let committedEnd = min(end, committed.count)
            for pos in start..<committedEnd {
                if incoming[pos - start] != committed[pos] {
                    failClosed("attempt \(currentAttempt) diverged from emitted prefix at offset \(pos)")
                    return false
                }
            }
        }

        // Fast-path: check overlap/adjacency against sorted disjoint intervals and coalesce.
        var mergeStart = start
        var mergeEnd = end
        var firstAffected: Int?
        var lastAffected: Int?

        for idx in pending.indices {
            let ex = pending[idx]
            let exStart = ex.offset
            let exEnd = exStart + ex.scalars.count

            if exEnd < start {
                continue
            }
            if exStart > end {
                break
            }

            // Overlap check (strictly overlapping interior).
            let ovStart = max(start, exStart)
            let ovEnd = min(end, exEnd)
            if ovStart < ovEnd {
                for pos in ovStart..<ovEnd {
                    if incoming[pos - start] != ex.scalars[pos - exStart] {
                        failClosed("conflicting out-of-order overlap at offset \(pos)")
                        return false
                    }
                }
            }

            // Entirely covered by a single existing coalesced interval.
            if exStart <= start && exEnd >= end {
                return true
            }

            if firstAffected == nil { firstAffected = idx }
            lastAffected = idx
            mergeStart = min(mergeStart, exStart)
            mergeEnd = max(mergeEnd, exEnd)
        }

        let mergedLength = mergeEnd - mergeStart
        var removedScalars = 0
        if let first = firstAffected, let last = lastAffected {
            for idx in first...last {
                removedScalars += pending[idx].scalars.count
            }
        }
        let newPendingScalarCount = pendingScalarCount - removedScalars + mergedLength
        guard scalars.count <= Self.maxBufferScalars,
              newPendingScalarCount <= Self.maxBufferScalars - scalars.count else {
            failClosed("out-of-order stream buffer budget exceeded")
            return false
        }

        if let first = firstAffected, let last = lastAffected {
            var merged: [UnicodeScalar] = []
            merged.reserveCapacity(mergedLength)

            var cursor = mergeStart
            var exIdx = first
            while cursor < mergeEnd {
                if exIdx <= last {
                    let ex = pending[exIdx]
                    let exStart = ex.offset
                    let exEnd = exStart + ex.scalars.count
                    if cursor < exStart {
                        // Gap before existing interval must be covered by incoming.
                        let segEnd = min(exStart, end)
                        merged.append(contentsOf: incoming[(cursor - start)..<(segEnd - start)])
                        cursor = segEnd
                    } else {
                        if cursor < exEnd {
                            merged.append(contentsOf: ex.scalars[(cursor - exStart)..<ex.scalars.count])
                            cursor = exEnd
                        }
                        exIdx += 1
                    }
                } else {
                    merged.append(contentsOf: incoming[(cursor - start)..<(end - start)])
                    cursor = end
                }
            }

            pending.replaceSubrange(first...last, with: [PendingChunk(offset: mergeStart, scalars: merged)])
            pendingScalarCount = newPendingScalarCount
            return true
        }

        guard pending.count < Self.maxPendingChunks else {
            failClosed("too many out-of-order stream chunks")
            return false
        }

        let insertIdx = pending.firstIndex(where: { $0.offset > start }) ?? pending.count
        pending.insert(PendingChunk(offset: start, scalars: incoming), at: insertIdx)
        pendingScalarCount = newPendingScalarCount
        return true
    }

    private mutating func extractCompletedLines() -> [String] {
        guard scalars.count >= committed.count else { return [] }
        nextEmitOffset = max(nextEmitOffset, committed.count)

        var emitted: [String] = []
        var idx = nextEmitOffset
        while idx < scalars.count {
            if scalars[idx] == "\n" {
                var lineEnd = idx
                if lineEnd > nextEmitOffset && scalars[lineEnd - 1] == "\r" {
                    lineEnd -= 1
                }
                let rawLine = scalars[nextEmitOffset..<lineEnd]
                committed.append(contentsOf: scalars[nextEmitOffset...idx])
                nextEmitOffset = idx + 1
                if !rawLine.isEmpty {
                    emittedCount += 1
                    emitted.append(Self.makeString(rawLine))
                }
                idx = nextEmitOffset
            } else {
                idx += 1
            }
        }
        return emitted
    }

    private static func makeString(_ slice: ArraySlice<UnicodeScalar>) -> String {
        String(String.UnicodeScalarView(slice))
    }
}

/// Strict parser for concise single-line desktop action commands.
/// Validates AX point IDs against `points.indices`, coordinates against `0...1000`,
/// and rejects partial, unclosed, multi-line, control-char, or malformed commands.
enum LineCommandParser {
    private enum Token {
        case word(String)
        case quoted(String)
    }

    private static let validClickModifiers: Set<String> = [
        "cmd", "command", "ctrl", "control", "opt", "option", "alt", "shift", "fn"
    ]
    private static let validHotkeyModifiers: Set<String> = [
        "cmd", "command", "meta", "⌘",
        "ctrl", "control", "⌃",
        "opt", "option", "alt", "⌥",
        "shift", "⇧"
    ]
    private static let validHotkeyKeys: Set<String> = [
        "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
        "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
        "=", "-", "]", "[", "'", ";", "\\", ",", "/", ".", "`",
        "return", "enter", "tab", "space", "delete", "backspace",
        "escape", "esc", "forwarddelete", "home", "end",
        "pageup", "pagedown", "left", "right", "down", "up",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12"
    ]
    private static let validDirections: Set<String> = ["up", "down", "left", "right"]

    /// Quick heuristic to detect JSON-formatted responses so JSON text is never
    /// misread as line-protocol commands during streaming.
    static func isLikelyJSON(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") { return true }
        if trimmed.hasPrefix("```") {
            let lines = trimmed.split(maxSplits: 2, omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" })
            if let first = lines.first?.trimmingCharacters(in: .whitespaces).lowercased(),
               first == "```json" {
                return true
            }
            if lines.count >= 2 {
                let body = lines[1].trimmingCharacters(in: .whitespaces)
                if body.hasPrefix("{") { return true }
            }
        }
        return false
    }

    static func parse(_ line: String, points: [[Int]]) -> Helium.Decision? {
        parse(line, pointCount: points.count)
    }

    static func parse(_ line: String, pointCount: Int) -> Helium.Decision? {
        var scalars = line.unicodeScalars
        if scalars.last == "\n" {
            scalars.removeLast()
            if scalars.last == "\r" { scalars.removeLast() }
        }
        // Reject embedded newlines/CR/Unicode line separators (must be a single complete line).
        guard !scalars.contains(where: isLineBreak) else { return nil }
        guard let tokens = tokenize(String(scalars)), !tokens.isEmpty else { return nil }
        guard case .word(let rawVerb) = tokens[0] else { return nil }

        let verb = rawVerb.lowercased()
        let args = Array(tokens.dropFirst())

        switch verb {
        case "click":
            return parseClick(args, right: false, clickCount: 1, allowMultiID: true, pointCount: pointCount)
        case "double":
            return parseClick(args, right: false, clickCount: 2, allowMultiID: false, pointCount: pointCount)
        case "triple":
            return parseClick(args, right: false, clickCount: 3, allowMultiID: false, pointCount: pointCount)
        case "right":
            return parseClick(args, right: true, clickCount: 1, allowMultiID: false, pointCount: pointCount)
        case "hover":
            return parseHover(args, pointCount: pointCount)
        case "type":
            return parseType(args, pointCount: pointCount)
        case "scroll":
            return parseScroll(args)
        case "press", "hotkey":
            return parsePress(args)
        case "wait":
            return parseWait(args)
        case "say":
            return parseSay(args)
        case "none":
            guard args.isEmpty else { return nil }
            return .ignore
        case "drag":
            return parseDrag(args)
        case "zoom":
            return parseZoom(args)
        case "open":
            return parseOpen(args)
        case "undo":
            guard args.isEmpty else { return nil }
            return .undo
        case "dismiss":
            guard args.isEmpty else { return nil }
            return .dismiss
        default:
            return nil
        }
    }

    /// Parses a complete multi-line response where every non-empty line (excluding optional
    /// outer markdown code fences) must be a valid single-line command.
    /// Uses LF / CRLF line boundaries aligned with `StreamGuard` (bare `\r` is rejected).
    /// Fail-closed: returns `nil` if any non-empty line is malformed or if no commands exist.
    static func parseScript(_ raw: String, points: [[Int]]) -> [Helium.Decision]? {
        parseScript(raw, pointCount: points.count)
    }

    static func parseScript(_ raw: String, pointCount: Int) -> [Helium.Decision]? {
        var lines = splitAlignedLines(raw).map(trimHorizontalWhitespace).filter { !$0.isEmpty }
        guard let start = lines.first, !start.hasPrefix("{"),
              !start.unicodeScalars.contains(where: isLineBreak) else { return nil }

        if lines.count >= 3,
           let first = lines.first, first.hasPrefix("```"),
           let last = lines.last, last == "```" {
            lines.removeFirst()
            lines.removeLast()
        }

        var decisions: [Helium.Decision] = []
        decisions.reserveCapacity(lines.count)
        for line in lines {
            guard let decision = parse(line, pointCount: pointCount) else { return nil }
            decisions.append(decision)
        }
        return decisions
    }

    /// Safety gate helper for line-streamed decisions: returns a non-nil reason if the decision
    /// triggers `SafetyGuard` (e.g., high-risk hotkeys or sensitive terms in typed/opened text).
    static func riskReason(for decision: Helium.Decision) -> String? {
        switch decision {
        case .hotkey(let keys, _):
            return SafetyGuard.riskReason(action: "hotkey", detail: keys)
        case .type(let text, _, _, _, _, _, let label):
            if let r = SafetyGuard.riskReason(action: "type", detail: text) { return r }
            if let label, let r = SafetyGuard.riskReason(action: "type", detail: label) { return r }
            return nil
        case .open(let name, _):
            return SafetyGuard.riskReason(action: "open", detail: name)
        case .click(_, _, _, _, _, let label):
            if let label { return SafetyGuard.riskReason(action: "click", detail: label) }
            return nil
        default:
            return nil
        }
    }

    // MARK: - Command Parsers

    private static func parseClick(
        _ args: [Token],
        right: Bool,
        clickCount: Int,
        allowMultiID: Bool,
        pointCount: Int
    ) -> Helium.Decision? {
        guard !args.isEmpty else { return nil }
        var words: [String] = []
        for token in args {
            guard case .word(let w) = token else { return nil }
            words.append(w)
        }

        var modifiers: [String] = []
        var idx = 0
        if words.count >= 2, let parsedMods = parseModifierList(words[0]) {
            modifiers = parsedMods
            idx = 1
        }
        let targetWords = Array(words[idx...])
        guard !targetWords.isEmpty else { return nil }

        if targetWords[0].hasPrefix("#") {
            let maxCount = allowMultiID ? 8 : 1
            guard targetWords.count <= maxCount else { return nil }
            var ids: [Int] = []
            ids.reserveCapacity(targetWords.count)
            for token in targetWords {
                guard let id = parseID(token, pointCount: pointCount) else { return nil }
                ids.append(id)
            }
            return .click(ids: ids, coords: [], right: right, clickCount: clickCount, modifiers: modifiers, label: nil)
        }

        guard targetWords.count == 2,
              let x = parseCoord(targetWords[0]),
              let y = parseCoord(targetWords[1]) else { return nil }
        return .click(ids: [], coords: [(x, y)], right: right, clickCount: clickCount, modifiers: modifiers, label: nil)
    }

    private static func parseHover(_ args: [Token], pointCount: Int) -> Helium.Decision? {
        if args.count == 1, case .word(let w) = args[0], let id = parseID(w, pointCount: pointCount) {
            return .hover(id: id, x: nil, y: nil, label: nil)
        }
        if args.count == 2,
           case .word(let wx) = args[0], case .word(let wy) = args[1],
           let x = parseCoord(wx), let y = parseCoord(wy) {
            return .hover(id: nil, x: x, y: y, label: nil)
        }
        return nil
    }

    private static func parseType(_ args: [Token], pointCount: Int) -> Helium.Decision? {
        guard !args.isEmpty else { return nil }

        var id: Int?
        var x: Int?
        var y: Int?
        let text: String
        let flagStart: Int

        switch args[0] {
        case .quoted(let value):
            text = value
            flagStart = 1
        case .word(let first):
            if first.hasPrefix("#") {
                guard args.count >= 2,
                      let parsedID = parseID(first, pointCount: pointCount),
                      case .quoted(let value) = args[1] else { return nil }
                id = parsedID
                text = value
                flagStart = 2
            } else {
                guard args.count >= 3,
                      case .word(let second) = args[1],
                      let px = parseCoord(first),
                      let py = parseCoord(second),
                      case .quoted(let value) = args[2] else { return nil }
                x = px
                y = py
                text = value
                flagStart = 3
            }
        }

        var clear = false
        var submit = false
        for token in args[flagStart...] {
            guard case .word(let flag) = token else { return nil }
            switch flag.lowercased() {
            case "clear":
                guard !clear else { return nil }
                clear = true
            case "submit":
                guard !submit else { return nil }
                submit = true
            default:
                return nil
            }
        }

        guard !text.isEmpty || clear || submit else { return nil }
        return .type(text: String(text.prefix(500)), id: id, x: x, y: y, clear: clear, submit: submit, label: nil)
    }

    private static func parseScroll(_ args: [Token]) -> Helium.Decision? {
        guard (1...4).contains(args.count) else { return nil }
        var words: [String] = []
        for token in args {
            guard case .word(let w) = token else { return nil }
            words.append(w)
        }

        let dir = words[0].lowercased()
        guard validDirections.contains(dir) else { return nil }

        if words.count == 1 {
            return .scroll(direction: dir, amount: 4, x: nil, y: nil)
        }
        guard let amount = parsePositiveInt(words[1]), (1...12).contains(amount) else { return nil }
        if words.count == 2 {
            return .scroll(direction: dir, amount: amount, x: nil, y: nil)
        }
        guard words.count == 4,
              let x = parseCoord(words[2]),
              let y = parseCoord(words[3]) else { return nil }
        return .scroll(direction: dir, amount: amount, x: x, y: y)
    }

    private static func parsePress(_ args: [Token]) -> Helium.Decision? {
        guard args.count == 1, case .word(let keys) = args[0] else { return nil }
        guard (1...40).contains(keys.count),
              !keys.hasPrefix("+"),
              !keys.hasSuffix("+"),
              !keys.contains("++") else { return nil }
        let parts = keys.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.count <= 5, let keyToken = parts.last else { return nil }
        guard validHotkeyKeys.contains(keyToken) else { return nil }
        for mod in parts.dropLast() {
            guard validHotkeyModifiers.contains(mod) else { return nil }
        }
        return .hotkey(keys: keys, label: nil)
    }

    private static func parseWait(_ args: [Token]) -> Helium.Decision? {
        guard args.count == 1, case .word(let raw) = args[0] else { return nil }
        let lower = raw.lowercased()
        let seconds: Double
        if lower.hasSuffix("ms") {
            let num = String(lower.dropLast(2))
            guard let ms = parsePositiveInt(num), (1...10_000).contains(ms) else { return nil }
            seconds = Double(ms) / 1000.0
        } else if lower.hasSuffix("s") {
            let num = String(lower.dropLast())
            guard let secs = parseStrictDecimal(num), secs > 0, secs <= 10.0 else { return nil }
            seconds = secs
        } else if lower.contains(".") {
            guard let secs = parseStrictDecimal(lower), secs > 0, secs <= 10.0 else { return nil }
            seconds = secs
        } else {
            guard let ms = parsePositiveInt(lower), (1...10_000).contains(ms) else { return nil }
            seconds = Double(ms) / 1000.0
        }
        return .wait(min(4.0, max(0.4, seconds)))
    }

    private static func parseSay(_ args: [Token]) -> Helium.Decision? {
        guard args.count == 1, case .quoted(let raw) = args[0] else { return nil }
        let msg = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty, msg.count <= 600 else { return nil }
        return .answer(msg)
    }

    private static func parseDrag(_ args: [Token]) -> Helium.Decision? {
        guard args.count == 4 else { return nil }
        var coords: [Int] = []
        for token in args {
            guard case .word(let w) = token, let v = parseCoord(w) else { return nil }
            coords.append(v)
        }
        return .drag(fromX: coords[0], fromY: coords[1], toX: coords[2], toY: coords[3], label: nil)
    }

    private static func parseZoom(_ args: [Token]) -> Helium.Decision? {
        guard args.count == 2 || args.count == 3 else { return nil }
        guard case .word(let wx) = args[0], case .word(let wy) = args[1],
              let x = parseCoord(wx), let y = parseCoord(wy) else { return nil }
        var span = 260
        if args.count == 3 {
            guard case .word(let ws) = args[2],
                  let parsed = parsePositiveInt(ws),
                  (120...600).contains(parsed) else { return nil }
            span = parsed
        }
        return .zoom(x: x, y: y, span: span, label: nil)
    }

    private static func parseOpen(_ args: [Token]) -> Helium.Decision? {
        guard args.count == 1 || args.count == 2 else { return nil }
        guard case .quoted(let name) = args[0] else { return nil }
        // Forbid all control characters (including \t, \n, \r) in application names.
        guard !name.unicodeScalars.contains(where: isDisallowedOpenScalar) else { return nil }
        let cleaned = name.trimmingCharacters(in: .whitespaces)
        guard (1...80).contains(cleaned.count), !cleaned.contains("/") else { return nil }
        var followUp = false
        if args.count == 2 {
            guard case .word(let flag) = args[1], flag.lowercased() == "followup" else { return nil }
            followUp = true
        }
        return .open(cleaned, followUp: followUp)
    }

    // MARK: - Low-Level Helpers

    private static func splitAlignedLines(_ text: String) -> [String] {
        var result: [String] = []
        var current: [UnicodeScalar] = []
        for s in text.unicodeScalars {
            if s == "\n" {
                if current.last == "\r" {
                    current.removeLast()
                }
                result.append(String(String.UnicodeScalarView(current)))
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(s)
            }
        }
        result.append(String(String.UnicodeScalarView(current)))
        return result
    }

    private static func trimHorizontalWhitespace(_ line: String) -> String {
        let scalars = Array(line.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end && (scalars[start] == " " || scalars[start] == "\t") { start += 1 }
        while end > start && (scalars[end - 1] == " " || scalars[end - 1] == "\t") { end -= 1 }
        return String(String.UnicodeScalarView(scalars[start..<end]))
    }

    private static func isLineBreak(_ s: UnicodeScalar) -> Bool {
        s == "\n" || s == "\r" || s.value == 0x0085 || s.value == 0x2028 || s.value == 0x2029
    }

    private static func isDisallowedScalar(_ s: UnicodeScalar, allowTab: Bool) -> Bool {
        if allowTab && s == "\t" { return false }
        let v = s.value
        if v < 0x20 || (v >= 0x7F && v <= 0x9F) { return true }
        switch s.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned:
            return true
        default:
            return false
        }
    }

    private static func isDisallowedOpenScalar(_ s: UnicodeScalar) -> Bool {
        isDisallowedScalar(s, allowTab: false)
    }

    private static func parseStrictDecimal(_ raw: String) -> Double? {
        guard !raw.isEmpty, raw.count <= 16 else { return nil }
        var seenDot = false
        var digitsBefore = 0
        var digitsAfter = 0
        for s in raw.unicodeScalars {
            if s >= "0" && s <= "9" {
                if seenDot { digitsAfter += 1 } else { digitsBefore += 1 }
            } else if s == "." && !seenDot {
                seenDot = true
            } else {
                return nil
            }
        }
        guard digitsBefore > 0, (!seenDot || digitsAfter > 0) else { return nil }
        guard let value = Double(raw), value.isFinite else { return nil }
        return value
    }

    private static func parseID(_ raw: String, pointCount: Int) -> Int? {
        guard raw.hasPrefix("#"), raw.count >= 2 else { return nil }
        let digits = raw.dropFirst()
        guard digits.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let id = Int(digits),
              (0..<pointCount).contains(id) else { return nil }
        return id
    }

    private static func parseCoord(_ raw: String) -> Int? {
        guard !raw.isEmpty,
              raw.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let value = Int(raw),
              (0...1000).contains(value) else { return nil }
        return value
    }

    private static func parsePositiveInt(_ raw: String) -> Int? {
        guard !raw.isEmpty,
              raw.unicodeScalars.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let value = Int(raw),
              value > 0 else { return nil }
        return value
    }

    private static func parseModifierList(_ raw: String) -> [String]? {
        guard !raw.isEmpty, !raw.hasPrefix("+"), !raw.hasSuffix("+") else { return nil }
        let parts = raw.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ validClickModifiers.contains($0) }) else { return nil }
        return parts
    }

    /// Strict single-line tokenizer. Rejects unclosed quotes, dangling escapes,
    /// non-printable/format control characters, and quotes glued directly to bare tokens.
    private static func tokenize(_ line: String) -> [Token]? {
        let scalars = Array(line.unicodeScalars)
        var tokens: [Token] = []
        var i = 0
        let count = scalars.count

        while i < count {
            while i < count && (scalars[i] == " " || scalars[i] == "\t") {
                i += 1
            }
            if i >= count { break }

            if scalars[i] == "\"" {
                i += 1
                var value: [UnicodeScalar] = []
                var closed = false
                while i < count {
                    let s = scalars[i]
                    if s == "\\" {
                        i += 1
                        guard i < count else { return nil }
                        switch scalars[i] {
                        case "\"": value.append("\"")
                        case "\\": value.append("\\")
                        case "n": value.append("\n")
                        case "t": value.append("\t")
                        case "r": value.append("\r")
                        default: return nil
                        }
                        i += 1
                    } else if s == "\"" {
                        closed = true
                        i += 1
                        break
                    } else {
                        guard !isDisallowedScalar(s, allowTab: true) else { return nil }
                        value.append(s)
                        i += 1
                    }
                }
                guard closed else { return nil }
                if i < count && scalars[i] != " " && scalars[i] != "\t" {
                    return nil
                }
                tokens.append(.quoted(String(String.UnicodeScalarView(value))))
            } else {
                let start = i
                while i < count && scalars[i] != " " && scalars[i] != "\t" {
                    let s = scalars[i]
                    if s == "\"" || isDisallowedScalar(s, allowTab: false) { return nil }
                    i += 1
                }
                tokens.append(.word(String(String.UnicodeScalarView(scalars[start..<i]))))
            }
        }
        return tokens
    }
}

/// Fail-closed policy governing live mid-stream execution and bounded multi-step batching.
enum StreamBatchPolicy {
    static let maxBatchSteps = 4

    private static let blockedLiveExactHotkeys: Set<String> = [
        "return", "enter", "delete", "backspace", "forwarddelete"
    ]
    private static let blockedLiveCommandKeys: Set<String> = ["w", "q", "v", "x", "s"]

    /// Terminal decisions after which no subsequent batched step should execute.
    static func isTerminal(_ decision: Helium.Decision) -> Bool {
        switch decision {
        case .answer, .ignore, .dismiss, .undo, .zoom, .screen, .mode, .annotate, .teach, .search, .cursor:
            return true
        case .open, .click, .hover, .type, .hotkey, .menubar, .scroll, .drag, .remember, .forget, .wait:
            return false
        }
    }

    /// Strict fail-closed gate for **mid-stream** execution (before ACP `end_turn`).
    /// Only low-risk in-window UI steps pass; everything else waits safely for `end_turn`.
    static func isLiveStreamable(_ decision: Helium.Decision, controls: [String] = []) -> Bool {
        if LineCommandParser.riskReason(for: decision) != nil {
            return false
        }

        switch decision {
        case .click(let ids, let coords, let right, let clickCount, let modifiers, let label):
            guard !right, clickCount == 1, modifiers.isEmpty else { return false }
            guard ids.count + coords.count == 1 else { return false }
            if let label, SafetyGuard.riskReason(action: "click", detail: label) != nil {
                return false
            }
            for id in ids where controls.indices.contains(id) {
                if SafetyGuard.riskReason(action: "click", detail: controls[id]) != nil {
                    return false
                }
            }
            return true

        case .hover(let id, _, _, let label):
            if let label, SafetyGuard.riskReason(action: "hover", detail: label) != nil {
                return false
            }
            if let id, controls.indices.contains(id),
               SafetyGuard.riskReason(action: "click", detail: controls[id]) != nil {
                return false
            }
            return true

        case .scroll:
            return true

        case .wait(let secs):
            return secs.isFinite && secs >= 0 && secs <= 2.0

        case .type(let text, let id, _, _, _, let submit, let label):
            guard !submit, !text.isEmpty else { return false }
            if SafetyGuard.riskReason(action: "type", detail: text) != nil {
                return false
            }
            if let label, SafetyGuard.riskReason(action: "type", detail: label) != nil {
                return false
            }
            if let id, controls.indices.contains(id),
               SafetyGuard.riskReason(action: "type", detail: controls[id]) != nil {
                return false
            }
            return true

        case .hotkey(let keys, let label):
            if SafetyGuard.riskReason(action: "hotkey", detail: keys) != nil {
                return false
            }
            if let label, SafetyGuard.riskReason(action: "hotkey", detail: label) != nil {
                return false
            }
            let normalized = keys
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: " ", with: "")
            var modifiers = Set<String>()
            var baseKey: String?
            for part in normalized.split(separator: "+", omittingEmptySubsequences: false) {
                let key = part.trimmingCharacters(in: .whitespacesAndNewlines)
                switch key {
                case "cmd", "command", "meta", "⌘": modifiers.insert("cmd")
                case "ctrl", "control", "⌃": modifiers.insert("ctrl")
                case "opt", "option", "alt", "⌥": modifiers.insert("opt")
                case "shift", "⇧": modifiers.insert("shift")
                default:
                    guard !key.isEmpty, baseKey == nil else { return false }
                    baseKey = key
                }
            }
            guard let baseKey, !blockedLiveExactHotkeys.contains(baseKey) else { return false }
            return !modifiers.contains("cmd") || !blockedLiveCommandKeys.contains(baseKey)

        case .open, .drag, .menubar, .annotate, .teach, .undo, .remember, .forget,
             .mode, .dismiss, .answer, .ignore, .screen, .cursor, .zoom, .search:
            return false
        }
    }

    /// Trims a parsed batch to at most `max(1, maxSteps)` decisions, stopping immediately
    /// after the first terminal decision so nothing executes after `.answer`/`.zoom`/`.undo`/`.ignore`.
    static func trimBatch(_ decisions: [Helium.Decision], maxSteps: Int = maxBatchSteps) -> [Helium.Decision] {
        let cap = max(1, maxSteps)
        var trimmed: [Helium.Decision] = []
        trimmed.reserveCapacity(min(decisions.count, cap))
        for decision in decisions {
            trimmed.append(decision)
            if isTerminal(decision) || trimmed.count >= cap {
                break
            }
        }
        return trimmed
    }
}
