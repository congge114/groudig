import AppKit
import CoreGraphics
import Foundation

/// Read-only verdict returned by He during autonomous post-action outcome monitoring.
enum OutcomeWatchVerdict: Equatable, Sendable {
    case ok
    case pending
    case issue(String)
}

/// Pure, bounded scheduling & verdict-parsing policy for post-action outcome monitoring.
/// Zero side effects so all timing, cap, cooldown, and parser edge cases are deterministically testable.
struct OutcomeWatchPolicy: Equatable, Sendable {
    static let pollInterval: Double = 1.2
    static let minInitialWait: Double = 1.5
    static let minCheckInterval: Double = 3.5
    static let maxModelChecks: Int = 2
    static let staticFallbackMinElapsed: Double = 9.0
    static let staticFallbackRatio: Double = 0.7
    static let maxIssueChars: Int = 240

    enum StepAction: Equatable, Sendable {
        case stopExpired
        case wait
        case check(reason: String)
    }

    let spec: Helium.WatchSpec
    let startedAt: Double
    private(set) var checksPerformed: Int = 0
    private(set) var lastCheckAt: Double? = nil
    private(set) var hasSeenChange: Bool = false

    init(spec: Helium.WatchSpec, startedAt: Double) {
        self.spec = spec
        self.startedAt = startedAt
    }

    mutating func evaluate(at time: Double, visualChanged: Bool) -> StepAction {
        guard time.isFinite, startedAt.isFinite else { return .stopExpired }
        let elapsed = time - startedAt
        if checksPerformed >= Self.maxModelChecks || elapsed >= spec.seconds {
            return .stopExpired
        }
        if visualChanged {
            hasSeenChange = true
            guard elapsed >= Self.minInitialWait else { return .wait }
            if let last = lastCheckAt, (time - last) < Self.minCheckInterval {
                return .wait
            }
            return .check(reason: "界面已变化")
        }
        if checksPerformed == 0 && !hasSeenChange {
            let fallbackAt = min(Self.staticFallbackMinElapsed, spec.seconds * Self.staticFallbackRatio)
            if elapsed >= fallbackAt {
                return .check(reason: "定时复核")
            }
        }
        return .wait
    }

    mutating func markChecked(at time: Double) {
        checksPerformed += 1
        lastCheckAt = time
    }

    static func parseVerdict(_ raw: String) -> OutcomeWatchVerdict {
        let trimmed = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .pending }
        let upper = trimmed.uppercased()

        let issuePrefixes = ["[ISSUE]", "【ISSUE】", "ISSUE:", "ISSUE："]
        for prefix in issuePrefixes where upper.hasPrefix(prefix) {
            let body = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":：-—")))
            guard !body.isEmpty else { return .pending }
            return .issue(cappedIssue(body))
        }

        let okPrefixes = ["[OK]", "【OK】", "OK"]
        for prefix in okPrefixes where upper == prefix || upper.hasPrefix(prefix + " ") ||
            upper.hasPrefix(prefix + "。") || upper.hasPrefix(prefix + "，") ||
            upper.hasPrefix(prefix + ":") || upper.hasPrefix(prefix + "：") ||
            upper.hasPrefix(prefix + "\n") {
            return .ok
        }

        let pendingPrefixes = ["[PENDING]", "【PENDING】", "PENDING"]
        for prefix in pendingPrefixes where upper == prefix || upper.hasPrefix(prefix + " ") ||
            upper.hasPrefix(prefix + "。") || upper.hasPrefix(prefix + "，") ||
            upper.hasPrefix(prefix + ":") || upper.hasPrefix(prefix + "：") ||
            upper.hasPrefix(prefix + "\n") {
            return .pending
        }

        // Fail-safe fallback when the model omits explicit bracket tags:
        // only alert on unambiguous failure wording without negation.
        let negations = ["未发现", "没有发现", "没有出现", "未出现", "无异常", "无报错", "已成功", "发送成功", "提交成功", "正常发出"]
        if negations.contains(where: { trimmed.contains($0) }) {
            return .pending
        }
        let failureSignals = [
            "发送失败", "提交失败", "上传失败", "保存失败", "下载失败", "发布失败",
            "网络错误", "连接失败", "红色感叹号", "未能发送", "未能提交",
            "编译错误", "运行错误", "异常提示", "报错提示"
        ]
        if failureSignals.contains(where: { trimmed.contains($0) }) {
            return .issue(cappedIssue(trimmed))
        }
        return .pending
    }

    private static func cappedIssue(_ text: String) -> String {
        text.count > maxIssueChars ? String(text.prefix(maxIssueChars - 1)) + "…" : text
    }
}

/// Silent, strictly read-only, bounded background monitor triggered only when He decides
/// a completed action carries asynchronous failure risk (e.g. send/submit/upload).
/// Never drives input, never sets `session.appBusy`, and never displays "看屏中" status text.
@MainActor
final class OutcomeWatcher {
    private weak var owner: Session?
    private let targetApp: NSRunningApplication
    private let targetPID: pid_t
    private let targetWindowID: CGWindowID
    private var policy: OutcomeWatchPolicy
    private var lastFingerprint: FrameFingerprint?
    private var task: Task<Void, Never>?
    private var stopped = false

    init(
        owner: Session,
        spec: Helium.WatchSpec,
        app: NSRunningApplication,
        windowID: CGWindowID,
        baseline: CGImage?
    ) {
        self.owner = owner
        self.targetApp = app
        self.targetPID = app.processIdentifier
        self.targetWindowID = windowID
        self.policy = OutcomeWatchPolicy(spec: spec, startedAt: now())
        self.lastFingerprint = baseline.flatMap { FrameMonitor.fingerprint(of: $0) }
    }

    func start() {
        guard !stopped, task == nil else { return }
        task = Task { @MainActor [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        task?.cancel()
        task = nil
        if let owner {
            owner.clearOutcomeWatcher(self)
        }
    }

    private func runLoop() async {
        defer { stop() }
        let sleepNanos = UInt64(OutcomeWatchPolicy.pollInterval * 1_000_000_000)

        while !Task.isCancelled && !stopped {
            try? await Task.sleep(nanoseconds: sleepNanos)
            guard !Task.isCancelled, !stopped, let owner, owner.isActiveOutcomeWatcher(self) else { return }

            // Stop immediately if target app terminated or privacy blocks it.
            guard !targetApp.isTerminated,
                  AXIsProcessTrusted(),
                  CGPreflightScreenCaptureAccess(),
                  PrivacyShield.shared.blockReason(app: targetApp, windowTitle: "") == nil else {
                return
            }

            // Pause passively if user is actively speaking/interacting, without interrupting them.
            guard owner.canRunOutcomeWatch else {
                if (now() - policy.startedAt) >= policy.spec.seconds { return }
                continue
            }

            guard let frame = try? await DesktopEngine.shared.capture(
                preferredApp: targetApp,
                fullScreen: false,
                windowOnly: true
            ) else {
                if (now() - policy.startedAt) >= policy.spec.seconds { return }
                continue
            }
            guard !Task.isCancelled, !stopped, owner.isActiveOutcomeWatcher(self) else { return }

            // Fail closed if window disappeared, switched, or entered a privacy-protected title/state.
            guard frame.app?.processIdentifier == targetPID,
                  frame.windowID == targetWindowID,
                  PrivacyShield.shared.blockReason(app: frame.app ?? targetApp, windowTitle: frame.windowTitle) == nil else {
                return
            }

            guard let currentFP = FrameMonitor.fingerprint(of: frame.cgImage) else { continue }
            let changedRegion: CGRect?
            if let prev = lastFingerprint {
                changedRegion = FrameMonitor.changedRegion(from: prev, to: currentFP)
            } else {
                lastFingerprint = currentFP
                changedRegion = nil
            }

            let step = policy.evaluate(at: now(), visualChanged: changedRegion != nil)
            switch step {
            case .stopExpired:
                return
            case .wait:
                continue
            case .check(let reason):
                guard let lease = owner.acquireIdleWatchHelium() else {
                    continue
                }
                defer { lease.release() }
                let checkedAt = now()
                policy.markChecked(at: checkedAt)
                lastFingerprint = currentFP
                let elapsedSec = Int(max(0, checkedAt - policy.startedAt).rounded())
                let regionNote: String? = changedRegion.map { r in
                    "局部变化范围 [\(Int(r.minX)),\(Int(r.minY)),\(Int(r.maxX)),\(Int(r.maxY))]（\(reason)）"
                } ?? reason

                guard let verdict = try? await lease.client.checkOutcomeWatch(
                    goal: policy.spec.goal,
                    image: frame.imageData,
                    mimeType: frame.mimeType,
                    appName: frame.appName,
                    windowTitle: frame.windowTitle,
                    elapsedSec: elapsedSec,
                    changedRegionNote: regionNote
                ) else {
                    continue
                }
                guard !Task.isCancelled, !stopped, owner.isActiveOutcomeWatcher(self),
                      !targetApp.isTerminated,
                      PrivacyShield.shared.blockReason(app: frame.app ?? targetApp, windowTitle: frame.windowTitle) == nil else {
                    return
                }

                switch verdict {
                case .ok:
                    owner.log("后续盯屏确认正常", "checkmark.shield")
                    return
                case .pending:
                    if policy.checksPerformed >= OutcomeWatchPolicy.maxModelChecks {
                        return
                    }
                case .issue(let message):
                    owner.log("后续盯屏发现异常", "exclamationmark.triangle.fill")
                    owner.publishOutcomeAlert(message)
                    return
                }
            }
        }
    }
}
