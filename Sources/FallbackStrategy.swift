import Foundation

/// Pure, unit-testable adaptive fallback state machine for desktop automation.
///
/// Tracks failed and ineffective attempts within a single user command, prevents
/// repeating the same failed/useless action signature, suggests untried alternative
/// strategies in Chinese, and enforces hard recovery/no-effect bounds.
struct StrategyTracker: Equatable, Sendable {
    enum ActionMethod: String, CaseIterable, Sendable {
        case clickControl
        case clickCoord
        case zoom
        case hover
        case type
        case hotkey
        case menubar
        case scroll
        case drag
        case open

        var displayName: String {
            switch self {
            case .clickControl: return "编号点击"
            case .clickCoord: return "坐标点击"
            case .zoom: return "局部放大"
            case .hover: return "悬停"
            case .type: return "输入"
            case .hotkey: return "快捷键"
            case .menubar: return "菜单栏"
            case .scroll: return "滚动"
            case .drag: return "拖拽"
            case .open: return "打开应用"
            }
        }
    }

    enum ErrorDisposition: Equatable, Sendable {
        case recoverable(reason: String)
        case terminal(reason: String)

        var isRecoverable: Bool {
            if case .recoverable = self { return true }
            return false
        }

        var isTerminal: Bool {
            if case .terminal = self { return true }
            return false
        }

        var reason: String {
            switch self {
            case .recoverable(let reason), .terminal(let reason):
                return reason
            }
        }
    }

    struct Attempt: Equatable, Sendable {
        enum Outcome: Equatable, Sendable {
            case failed(String)
            case noEffect
        }

        let method: ActionMethod
        let signature: String
        let summary: String
        let outcome: Outcome
    }

    // MARK: - Error Classification (Fail-Closed: Terminal Checked First)

    private static let terminalMarkers: [String] = [
        // Privacy / password / security
        "隐私保护", "密码", "敏感",
        // macOS permissions
        "辅助功能", "录制屏幕", "录屏", "权限",
        // User takeover / focus switch / cancellation / stop
        "前台已切换", "窗口已切换", "目标窗口已切换", "测试窗口已切换",
        "用户已接管", "急停", "已取消", "目标应用已退出", "目标应用在后台",
        // Safety confirmation / refusal
        "未执行", "已拒绝", "需要确认", "需用户确认"
    ]

    private static let recoverableMarkers: [String] = [
        "未找到菜单", "未找到顶层菜单", "菜单栏", "菜单项",
        "控件位置已变化", "没有可验证的目标窗口", "未定位到", "未找到悬停窗口",
        "无法确认可编辑", "拒绝后台输入", "未能核实输入结果",
        "不支持的快捷键", "不支持的修饰键", "不支持的按键", "快捷键无效",
        "未找到应用", "未找到可操作", "未找到可核对", "未找到目标",
        "ax 错误", "输入框已变化", "未确认已选中原文",
        "无法向目标窗口单独发送鼠标事件", "无法创建独立鼠标事件",
        "无法确认键盘的目标窗口", "没有可用的键盘窗口",
        "已到滚动区域边界", "拒绝了滚动", "当前不可用", "触发菜单"
    ]

    static func classifyError(_ error: Error) -> ErrorDisposition {
        if error is CancellationError {
            return .terminal(reason: "已取消")
        }
        return classifyErrorMessage(error.localizedDescription)
    }

    static func classifyErrorMessage(_ rawMessage: String) -> ErrorDisposition {
        let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = trimmed.isEmpty ? "操作失败" : String(trimmed.prefix(120))
        let lower = reason.lowercased()

        // Always fail-closed on terminal signals (privacy, permissions, cancellation, takeover, refusal).
        for marker in terminalMarkers {
            if lower.contains(marker.lowercased()) {
                return .terminal(reason: reason)
            }
        }

        for marker in recoverableMarkers {
            if lower.contains(marker.lowercased()) {
                return .recoverable(reason: reason)
            }
        }

        // Unknown errors fail closed as terminal so unexpected faults are never looped over.
        return .terminal(reason: reason)
    }

    // MARK: - Bounds & Tracked State

    let maxRecoveries: Int
    let maxConsecutiveNoEffect: Int
    let maxDuplicateSwitches: Int

    private(set) var attempts: [Attempt] = []
    private(set) var blockedSignatures: Set<String> = []
    private(set) var noEffectSignatures: Set<String> = []
    private(set) var recoveryCount: Int = 0
    private(set) var consecutiveNoEffect: Int = 0
    private(set) var duplicateSwitchCount: Int = 0
    private var lastPivotMethod: ActionMethod?

    init(
        maxRecoveries: Int = 4,
        maxConsecutiveNoEffect: Int = 3,
        maxDuplicateSwitches: Int = 3
    ) {
        self.maxRecoveries = max(1, maxRecoveries)
        self.maxConsecutiveNoEffect = max(1, maxConsecutiveNoEffect)
        self.maxDuplicateSwitches = max(1, maxDuplicateSwitches)
    }

    var isExhausted: Bool {
        recoveryCount > maxRecoveries ||
        consecutiveNoEffect >= maxConsecutiveNoEffect ||
        duplicateSwitchCount > maxDuplicateSwitches
    }

    // MARK: - Recording & Duplicate Interception

    private static func normalizedSignature(_ raw: String, method: ActionMethod, summary: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(method.rawValue):\(cleanSummary)"
    }

    private static func cleanSnippet(_ raw: String, limit: Int = 48) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    /// Records a recoverable failure, blocks its signature from being repeated, and
    /// returns `true` if another recovery attempt is still allowed (`!isExhausted`).
    @discardableResult
    mutating func recordFailure(
        method: ActionMethod,
        signature: String,
        summary: String,
        reason: String
    ) -> Bool {
        let normSig = Self.normalizedSignature(signature, method: method, summary: summary)
        let cleanSummary = Self.cleanSnippet(summary.isEmpty ? method.displayName : summary)
        let cleanReason = Self.cleanSnippet(reason.isEmpty ? "执行失败" : reason, limit: 60)

        blockedSignatures.insert(normSig)
        recoveryCount += 1
        lastPivotMethod = method
        appendAttempt(Attempt(
            method: method,
            signature: normSig,
            summary: cleanSummary,
            outcome: .failed(cleanReason)
        ))
        return !isExhausted
    }

    /// Records that an action executed cleanly but produced no observable UI effect.
    mutating func recordNoEffect(
        method: ActionMethod,
        signature: String,
        summary: String
    ) {
        let normSig = Self.normalizedSignature(signature, method: method, summary: summary)
        let cleanSummary = Self.cleanSnippet(summary.isEmpty ? method.displayName : summary)

        noEffectSignatures.insert(normSig)
        consecutiveNoEffect += 1
        lastPivotMethod = method
        appendAttempt(Attempt(
            method: method,
            signature: normSig,
            summary: cleanSummary,
            outcome: .noEffect
        ))
    }

    /// Resets the consecutive no-effect counter after an action makes real visible progress.
    mutating func recordProgress() {
        consecutiveNoEffect = 0
    }

    /// Returns `true` if `signature` already failed or produced no effect, instructing the caller
    /// to intercept the duplicate and ask the planner to switch to another strategy instead.
    mutating func shouldInterceptDuplicate(
        signature: String,
        method: ActionMethod,
        summary: String
    ) -> Bool {
        let normSig = Self.normalizedSignature(signature, method: method, summary: summary)
        guard blockedSignatures.contains(normSig) || noEffectSignatures.contains(normSig) else {
            return false
        }
        duplicateSwitchCount += 1
        lastPivotMethod = method
        return true
    }

    private mutating func appendAttempt(_ attempt: Attempt) {
        attempts.append(attempt)
        if attempts.count > 20 {
            attempts.removeFirst(attempts.count - 20)
        }
    }

    // MARK: - Ranked Alternative Suggestions & Prompt Context

    private struct CandidateAlternative {
        let method: ActionMethod?
        let label: String
    }

    private static func candidateAlternatives(for method: ActionMethod) -> [CandidateAlternative] {
        switch method {
        case .menubar:
            return [
                CandidateAlternative(method: .hotkey, label: "hotkey 快捷键"),
                CandidateAlternative(method: .clickControl, label: "click 界面按钮"),
                CandidateAlternative(method: nil, label: "cmd+shift+/ 搜索帮助菜单"),
                CandidateAlternative(method: .zoom, label: "zoom 局部放大定位")
            ]
        case .clickControl:
            return [
                CandidateAlternative(method: .zoom, label: "zoom 局部放大并用坐标点击"),
                CandidateAlternative(method: .menubar, label: "menubar 菜单栏命令"),
                CandidateAlternative(method: .hotkey, label: "hotkey 快捷键"),
                CandidateAlternative(method: .scroll, label: "scroll 滚动寻找目标")
            ]
        case .clickCoord:
            return [
                CandidateAlternative(method: .zoom, label: "zoom 局部放大重瞄"),
                CandidateAlternative(method: .clickControl, label: "click 编号控件"),
                CandidateAlternative(method: .menubar, label: "menubar 菜单栏"),
                CandidateAlternative(method: .hotkey, label: "hotkey 快捷键"),
                CandidateAlternative(method: .scroll, label: "scroll 滚动")
            ]
        case .type:
            return [
                CandidateAlternative(method: .clickControl, label: "先 click 或 zoom 聚焦输入框后再输入"),
                CandidateAlternative(method: .hotkey, label: "hotkey（如 cmd+l 地址栏 / cmd+f 查找）"),
                CandidateAlternative(method: nil, label: "clear=true 覆盖写入")
            ]
        case .scroll:
            return [
                CandidateAlternative(method: .hotkey, label: "hotkey（pagedown/pageup/space/down/up）"),
                CandidateAlternative(method: nil, label: "更换滚动坐标区域"),
                CandidateAlternative(method: .drag, label: "拖拽滚动条")
            ]
        case .hotkey:
            return [
                CandidateAlternative(method: .menubar, label: "menubar 菜单栏命令"),
                CandidateAlternative(method: .clickControl, label: "click 界面按钮"),
                CandidateAlternative(method: nil, label: "cmd+shift+/ 搜索帮助菜单")
            ]
        case .open:
            return [
                CandidateAlternative(method: nil, label: "改用中英文应用别名或已打开应用列表"),
                CandidateAlternative(method: .hotkey, label: "cmd+space Spotlight 搜索")
            ]
        case .hover, .drag:
            return [
                CandidateAlternative(method: .clickControl, label: "click 直接点击"),
                CandidateAlternative(method: .menubar, label: "menubar 菜单栏"),
                CandidateAlternative(method: .hotkey, label: "hotkey 快捷键"),
                CandidateAlternative(method: .zoom, label: "zoom 局部放大")
            ]
        case .zoom:
            return [
                CandidateAlternative(method: .clickControl, label: "click 编号控件"),
                CandidateAlternative(method: .menubar, label: "menubar 菜单栏命令"),
                CandidateAlternative(method: .hotkey, label: "hotkey 快捷键"),
                CandidateAlternative(method: .scroll, label: "scroll 滚动寻找目标")
            ]
        }
    }

    /// Returns ranked alternative strategy descriptions in plain Chinese, prioritizing
    /// methods that have not yet failed or produced no effect in this command.
    func suggestedAlternatives(for method: ActionMethod) -> [String] {
        let candidates = Self.candidateAlternatives(for: method)
        var triedMethods = Set(attempts.map(\.method))
        triedMethods.insert(method)

        let untried = candidates.filter { candidate in
            guard let candidateMethod = candidate.method else { return true }
            return !triedMethods.contains(candidateMethod)
        }
        if !untried.isEmpty {
            return untried.map(\.label)
        }

        let otherMethod = candidates.filter { $0.method != method }
        if !otherMethod.isEmpty {
            return otherMethod.map(\.label)
        }

        return candidates.map(\.label)
    }

    /// Returns `""` when no failure or no-effect attempt has occurred (zero overhead on normal paths),
    /// otherwise returns a concise, length-capped Chinese directive for the planner.
    func promptContext() -> String {
        guard !attempts.isEmpty else { return "" }

        // Keep the latest outcome per unique signature, preserving most recent ordering (up to 6 items).
        var seen = Set<String>()
        var recentUnique: [Attempt] = []
        for attempt in attempts.reversed() {
            if seen.insert(attempt.signature).inserted {
                recentUnique.append(attempt)
                if recentUnique.count >= 6 { break }
            }
        }
        recentUnique.reverse()

        let bannedList = recentUnique.map { attempt -> String in
            let tag: String
            switch attempt.outcome {
            case .failed(let reason):
                tag = "失败：\(Self.cleanSnippet(reason, limit: 28))"
            case .noEffect:
                tag = "无界面变化"
            }
            return "\(attempt.method.rawValue)(\(Self.cleanSnippet(attempt.summary, limit: 22)))[\(tag)]"
        }.joined(separator: "、")

        let pivotMethod = lastPivotMethod ?? attempts.last!.method
        let alternatives = suggestedAlternatives(for: pivotMethod).prefix(4).joined(separator: "、")

        let full = "【遇阻换路提示】已失败/无效方式（禁止重复）：\(bannedList)；请改用其他可行方式：\(alternatives)。"
        let maxChars = 420
        guard full.count > maxChars else { return full }
        return String(full.prefix(maxChars - 1)) + "…"
    }

    /// Returns a clear Chinese explanation listing the strategies already tried when exhausted.
    func exhaustionSummary() -> String {
        guard !attempts.isEmpty else {
            return "已尝试多种操作方式但仍未能完成，已停止重复尝试。"
        }

        var seen = Set<String>()
        var labels: [String] = []
        for attempt in attempts {
            let key = "\(attempt.method.rawValue):\(attempt.summary)"
            if seen.insert(key).inserted {
                labels.append("\(attempt.method.displayName)（\(Self.cleanSnippet(attempt.summary, limit: 20))）")
                if labels.count >= 5 { break }
            }
        }
        let triedText = labels.joined(separator: "、")
        return "已尝试多种方式（\(triedText)）仍未生效或失败，已停止重复尝试，避免无效循环。"
    }
}
