import AppKit
import ApplicationServices
import Combine

/// Next-step directive returned by the coordinator/model during interactive guided teaching.
enum TeachStepResult {
    case highlight(
        items: [ScreenAnnotationItem],
        instruction: String,
        anchorTip: CGPoint?,
        app: NSRunningApplication?,
        targetRectCG: CGRect
    )
    case completed(summary: String)
    case stop(reason: String)
}

/// Skydive-style step-by-step interactive guided teaching controller.
/// Highlights each target persistently, points without ever clicking, observes user progress
/// passively via global input monitors and lightweight window polling, and auto-advances.
@MainActor
final class TeachCoach: ObservableObject {
    static let shared = TeachCoach()

    // MARK: - Published State

    @Published private(set) var active = false
    @Published private(set) var goal = ""
    @Published private(set) var stepNumber = 0
    @Published private(set) var currentInstruction = ""
    @Published private(set) var completedSteps: [String] = []

    // MARK: - Integrator Callbacks

    /// Updates the floating strip task status label.
    var onStatus: ((String) -> Void)?
    /// Shows live step subtitle / optional TTS narration.
    var onCaption: ((String) -> Void)?
    /// Called when teaching completes, times out, hits step limit, or stops.
    var onFinished: ((String) -> Void)?
    /// Requests the next guided step after the user finishes the current one.
    var onRequestNextStep: ((_ goal: String, _ completedSteps: [String], _ stepIndex: Int, _ app: NSRunningApplication?) async throws -> TeachStepResult)?

    // MARK: - Configuration Constants

    private let maxSteps = 10
    private let inactivityTimeout: Double = 60.0
    private let pollIntervalNs: UInt64 = 900_000_000        // 0.9s lightweight polling
    private let settleDelayNs: UInt64 = 550_000_000         // 0.55s UI animation settle
    private let typingDebounceNs: UInt64 = 1_050_000_000    // debounce plain typing before advancing
    private let stepGraceInterval: Double = 0.38            // ignore residual events right after step start
    private let hitMargin: CGFloat = 40.0                   // forgiving target proximity in points

    // MARK: - Runtime Tracking

    private struct WindowSnapshot: Equatable {
        let pid: pid_t
        let windowTitle: String
        let windowID: CGWindowID
    }

    private var stripFrame: NSRect = .zero
    private var targetApp: NSRunningApplication?
    private var currentItems: [ScreenAnnotationItem] = []
    private var currentTargetRectCG: CGRect = .zero
    private var currentAnchorTip: CGPoint?
    private var baselineWindow: WindowSnapshot?

    private var stepStartedAt: Double = 0
    private var lastActivityTime: Double = 0
    private var isAdvancing = false
    private var generation: UInt64 = 0

    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    private var pollTask: Task<Void, Never>?
    private var glideTask: Task<Void, Never>?
    private var advanceTask: Task<Void, Never>?
    private var typingDebounceTask: Task<Void, Never>?
    private var strayClickCheckTask: Task<Void, Never>?

    private init() {}

    // MARK: - Lifecycle

    /// Begins a step-by-step interactive teaching session with the initial step directive.
    func start(goal: String, firstStep: TeachStepResult, stripFrame: NSRect) {
        teardown(restPointer: false)

        self.goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        self.stripFrame = stripFrame
        self.completedSteps = []
        self.stepNumber = 0
        self.currentInstruction = ""
        self.active = true
        self.isAdvancing = false
        self.lastActivityTime = now()
        self.generation &+= 1

        installMonitors()
        startPolling()
        applyStep(firstStep)
    }

    /// Immediately stops teaching mode, clears persistent highlights, retracts pointer, and notifies completion.
    func stop(reason: String = "已退出教学指引") {
        let wasActive = active
        teardown(restPointer: true)
        guard wasActive else { return }

        let message = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        onStatus?("")
        if !message.isEmpty {
            onCaption?(message)
        }
        onFinished?(message)
    }

    /// Cleanly exits teaching mode and returns current progress so automated execution can take over seamlessly.
    func handoffToAuto() -> (goal: String, completed: [String], app: NSRunningApplication?)? {
        guard active, !goal.isEmpty else { return nil }

        let savedGoal = goal
        let savedCompleted = completedSteps
        let savedApp = resolvedActiveApp()

        teardown(restPointer: false)
        ActionPointer.desktop.setThinking(false)

        onStatus?("交由助手接管剩余步骤…")
        onCaption?("好的，剩下的步骤交给我来帮你完成。")
        return (goal: savedGoal, completed: savedCompleted, app: savedApp)
    }

    // MARK: - Voice Phrase Classifiers

    /// Recognizes spoken/typed phrases indicating the user wants to end guided teaching.
    static func isTeachExitPhrase(_ text: String) -> Bool {
        let normalized = normalizePhrase(text)
        guard !normalized.isEmpty else { return false }
        let phrases = [
            "退出教学",
            "我会了",
            "不用教了",
            "结束指引",
            "结束教学",
            "停止教学",
            "退出指引",
            "取消教学",
            "不用指引了"
        ]
        return phrases.contains { normalized.contains($0) }
    }

    /// Recognizes spoken/typed phrases indicating the user wants Groudig to take over and click automatically.
    static func isTeachHandoffPhrase(_ text: String) -> Bool {
        let normalized = normalizePhrase(text)
        guard !normalized.isEmpty else { return false }
        let phrases = [
            "剩下你帮我点",
            "你帮我点吧",
            "你来做吧",
            "帮我完成",
            "剩下的你帮我",
            "剩下你来做",
            "帮我点完",
            "你帮我操作",
            "交给你了",
            "你来接管",
            "帮我接着做"
        ]
        return phrases.contains { normalized.contains($0) }
    }

    private static func normalizePhrase(_ text: String) -> String {
        let trimmed = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let scalars = trimmed.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar) &&
            !CharacterSet.punctuationCharacters.contains(scalar)
        }
        return String(String.UnicodeScalarView(scalars))
    }

    // MARK: - Step Application

    private func applyStep(_ result: TeachStepResult) {
        guard active else { return }

        switch result {
        case .completed(let summary):
            let finalText = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "太棒了，所有步骤都已完成！"
                : summary
            if let tip = currentAnchorTip {
                ScreenAnnotator.shared.showRipple(at: tip, secondary: false)
            }
            stop(reason: finalText)

        case .stop(let reason):
            stop(reason: reason.isEmpty ? "已结束教学指引。" : reason)

        case .highlight(let items, let instruction, let anchorTip, let app, let targetRectCG):
            let nextStepIndex = stepNumber + 1
            guard nextStepIndex <= maxSteps else {
                stop(reason: "已完成 \(maxSteps) 步教学指引，如需继续请再告诉我。")
                return
            }

            stepNumber = nextStepIndex
            currentInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            currentItems = items
            currentTargetRectCG = targetRectCG
            currentAnchorTip = anchorTip ?? fallbackCocoaPoint(items: items, targetRectCG: targetRectCG)
            if let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                targetApp = app
            } else if targetApp == nil {
                targetApp = nonSelfFrontmostApp()
            }

            stepStartedAt = now()
            lastActivityTime = stepStartedAt
            isAdvancing = false
            baselineWindow = captureWindowSnapshot(fallbackApp: targetApp)

            let badge = "第\(stepNumber)步"
            let shortInstr = String(currentInstruction.prefix(18))
            onStatus?(shortInstr.isEmpty ? "教学 \(badge)" : "\(badge) · \(shortInstr)")
            if !currentInstruction.isEmpty {
                onCaption?("\(badge)：\(currentInstruction)")
            }

            // Persistent numbered highlight until user completes the step or teaching stops.
            ScreenAnnotator.shared.showAnnotations(items, duration: 0)

            // Glide pointer to guide visually (pointing ONLY — never clicks).
            if let tip = currentAnchorTip {
                pointWithoutClicking(to: tip, badge: badge)
            }
        }
    }

    private func pointWithoutClicking(to cocoaTip: CGPoint, badge: String) {
        glideTask?.cancel()
        let gen = generation
        let origin = CGPoint(x: stripFrame.midX, y: stripFrame.minY)
        glideTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await ActionPointer.desktop.glide(from: origin, to: cocoaTip, label: badge, pressed: false)
            guard !Task.isCancelled, self.active, self.generation == gen, !self.isAdvancing else { return }
            ActionPointer.desktop.setThinking(true, label: badge)
        }
    }

    // MARK: - Passive Input & Window Progress Monitors

    private func installMonitors() {
        removeMonitors()

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            let cocoaLocation = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.handleGlobalMouseUp(at: cocoaLocation)
            }
        }

        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            Task { @MainActor [weak self] in
                self?.handleGlobalKeyDown(keyCode: keyCode, modifiers: mods)
            }
        }
    }

    private func removeMonitors() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        let gen = generation
        pollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.active, self.generation == gen {
                try? await Task.sleep(nanoseconds: self.pollIntervalNs)
                guard !Task.isCancelled, self.active, self.generation == gen else { return }
                self.pollProgressTick()
            }
        }
    }

    private func pollProgressTick() {
        guard active, !isAdvancing else { return }

        let currentTime = now()
        if currentTime - lastActivityTime >= inactivityTimeout {
            stop(reason: "60 秒内没有操作，已自动结束教学指引。")
            return
        }

        guard currentTime - stepStartedAt >= stepGraceInterval else { return }

        guard let currentSnap = captureFrontmostNonSelfSnapshot() else { return }
        if baselineWindow == nil {
            baselineWindow = currentSnap
            return
        }

        if hasWindowChanged(from: baselineWindow, to: currentSnap) {
            lastActivityTime = currentTime
            triggerStepAdvance(rippleCocoaPoint: currentAnchorTip)
        } else if let base = baselineWindow,
                  base.pid == currentSnap.pid,
                  base.windowID == currentSnap.windowID,
                  base.windowTitle.isEmpty,
                  !currentSnap.windowTitle.isEmpty {
            baselineWindow = currentSnap
        }
    }

    private func handleGlobalMouseUp(at cocoaPoint: CGPoint) {
        guard active, !isAdvancing else { return }

        // Ignore clicks on Groudig's own floating strip.
        if !stripFrame.isEmpty && stripFrame.insetBy(dx: -8, dy: -8).contains(cocoaPoint) {
            return
        }

        let currentTime = now()
        lastActivityTime = currentTime
        guard currentTime - stepStartedAt >= stepGraceInterval else { return }

        let cgPoint = cocoaToCG(cocoaPoint)
        if isNearTarget(cocoaPoint: cocoaPoint, cgPoint: cgPoint) {
            triggerStepAdvance(rippleCocoaPoint: cocoaPoint)
            return
        }

        // Even if the user clicked an alternate control outside targetRectCG,
        // verify shortly afterward whether the click changed the active app/window.
        strayClickCheckTask?.cancel()
        let gen = generation
        strayClickCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard let self, !Task.isCancelled, self.active, !self.isAdvancing, self.generation == gen else { return }
            if let snap = self.captureFrontmostNonSelfSnapshot(),
               self.hasWindowChanged(from: self.baselineWindow, to: snap) {
                self.triggerStepAdvance(rippleCocoaPoint: cocoaPoint)
            }
        }
    }

    private func handleGlobalKeyDown(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        guard active, !isAdvancing else { return }

        // Ignore Groudig's own global hotkeys and Escape (used for double-Esc emergency stop).
        if keyCode == 53 && modifiers.isEmpty { return }                         // Escape
        if keyCode == 49 && modifiers == .control { return }                     // Control+Space
        if keyCode == 40 && modifiers == [.command, .shift] { return }           // Cmd+Shift+K

        let currentTime = now()
        lastActivityTime = currentTime
        guard currentTime - stepStartedAt >= stepGraceInterval else { return }

        // Action-committing keys and keyboard shortcuts advance right after settle delay.
        let isCommitKey = keyCode == 36 || keyCode == 76 || keyCode == 48 || keyCode == 49
        let isShortcut = !modifiers.intersection([.command, .control, .option]).isEmpty
        if isCommitKey || isShortcut {
            typingDebounceTask?.cancel()
            typingDebounceTask = nil
            triggerStepAdvance(rippleCocoaPoint: currentAnchorTip)
            return
        }

        // Plain typing keys: reset a short settle timer so we don't advance mid-word.
        typingDebounceTask?.cancel()
        let gen = generation
        typingDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: self?.typingDebounceNs ?? 1_050_000_000)
            guard let self, !Task.isCancelled, self.active, !self.isAdvancing, self.generation == gen else { return }
            self.triggerStepAdvance(rippleCocoaPoint: self.currentAnchorTip)
        }
    }

    // MARK: - Step Advancement

    private func triggerStepAdvance(rippleCocoaPoint: CGPoint?) {
        guard active, !isAdvancing else { return }
        isAdvancing = true
        typingDebounceTask?.cancel()
        typingDebounceTask = nil
        strayClickCheckTask?.cancel()
        strayClickCheckTask = nil
        glideTask?.cancel()
        glideTask = nil

        let gen = generation
        let finishedStep = stepNumber
        let finishedInstruction = currentInstruction
        let ripplePoint = rippleCocoaPoint ?? currentAnchorTip ?? fallbackCocoaPoint(items: currentItems, targetRectCG: currentTargetRectCG)

        advanceTask?.cancel()
        advanceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // Wait briefly for the target app's UI animation to settle.
            try? await Task.sleep(nanoseconds: self.settleDelayNs)
            guard !Task.isCancelled, self.active, self.generation == gen else { return }

            // Celebrate step completion with a cyan ripple and clear the completed box.
            ScreenAnnotator.shared.clearAnnotations()
            if let ripplePoint {
                ScreenAnnotator.shared.showRipple(at: ripplePoint, secondary: false)
            }

            let record = finishedInstruction.isEmpty
                ? "已完成第\(finishedStep)步"
                : "已完成第\(finishedStep)步：\(finishedInstruction)"
            self.completedSteps.append(record)
            self.lastActivityTime = now()

            if finishedStep >= self.maxSteps {
                self.stop(reason: "已完成 \(self.maxSteps) 步教学指引，如需继续请再告诉我。")
                return
            }

            guard let requester = self.onRequestNextStep else {
                self.stop(reason: "已完成当前指引步骤。")
                return
            }

            ActionPointer.desktop.setThinking(true, label: "下一步")
            self.onStatus?("已完成第\(finishedStep)步，观察下一步…")

            let nextIndex = finishedStep + 1
            let appForNextStep = self.resolvedActiveApp()
            let currentGoal = self.goal
            let history = self.completedSteps

            do {
                let nextResult = try await requester(currentGoal, history, nextIndex, appForNextStep)
                guard !Task.isCancelled, self.active, self.generation == gen else { return }
                self.isAdvancing = false
                self.applyStep(nextResult)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.active, self.generation == gen else { return }
                self.stop(reason: "教学指引已暂停：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Cleanup

    private func teardown(restPointer: Bool) {
        generation &+= 1
        active = false
        isAdvancing = false

        pollTask?.cancel()
        pollTask = nil
        glideTask?.cancel()
        glideTask = nil
        advanceTask?.cancel()
        advanceTask = nil
        typingDebounceTask?.cancel()
        typingDebounceTask = nil
        strayClickCheckTask?.cancel()
        strayClickCheckTask = nil

        removeMonitors()
        ScreenAnnotator.shared.clearAnnotations()

        if restPointer {
            ActionPointer.desktop.setThinking(false)
            ActionPointer.desktop.rest(after: 0.16)
        }

        goal = ""
        stepNumber = 0
        currentInstruction = ""
        completedSteps = []
        targetApp = nil
        currentItems = []
        currentTargetRectCG = .zero
        currentAnchorTip = nil
        baselineWindow = nil
        stepStartedAt = 0
        lastActivityTime = 0
    }

    // MARK: - Geometry & Window Helpers

    private func primaryMaxY() -> CGFloat {
        NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 900
    }

    private func cocoaToCG(_ cocoaPoint: CGPoint) -> CGPoint {
        CGPoint(x: cocoaPoint.x, y: primaryMaxY() - cocoaPoint.y)
    }

    private func cgToCocoa(_ cgPoint: CGPoint) -> CGPoint {
        CGPoint(x: cgPoint.x, y: primaryMaxY() - cgPoint.y)
    }

    private func fallbackCocoaPoint(items: [ScreenAnnotationItem], targetRectCG: CGRect) -> CGPoint? {
        if let first = items.first, !first.rect.isEmpty, !first.rect.isNull {
            return CGPoint(x: first.rect.midX, y: first.rect.midY)
        }
        if !targetRectCG.isEmpty && !targetRectCG.isNull {
            return cgToCocoa(CGPoint(x: targetRectCG.midX, y: targetRectCG.midY))
        }
        return nil
    }

    private func isNearTarget(cocoaPoint: CGPoint, cgPoint: CGPoint) -> Bool {
        if !currentTargetRectCG.isEmpty && !currentTargetRectCG.isNull {
            if currentTargetRectCG.insetBy(dx: -hitMargin, dy: -hitMargin).contains(cgPoint) {
                return true
            }
        }
        for item in currentItems where !item.rect.isEmpty && !item.rect.isNull {
            if item.rect.insetBy(dx: -hitMargin, dy: -hitMargin).contains(cocoaPoint) {
                return true
            }
        }
        return false
    }

    private func nonSelfFrontmostApp() -> NSRunningApplication? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return front
    }

    private func resolvedActiveApp() -> NSRunningApplication? {
        nonSelfFrontmostApp() ?? targetApp
    }

    private func captureFrontmostNonSelfSnapshot() -> WindowSnapshot? {
        guard let app = nonSelfFrontmostApp() else { return nil }
        return snapshotForApp(pid: app.processIdentifier)
    }

    private func captureWindowSnapshot(fallbackApp: NSRunningApplication?) -> WindowSnapshot? {
        if let front = nonSelfFrontmostApp() {
            return snapshotForApp(pid: front.processIdentifier)
        }
        if let fallbackApp, fallbackApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            return snapshotForApp(pid: fallbackApp.processIdentifier)
        }
        return nil
    }

    private func snapshotForApp(pid: pid_t) -> WindowSnapshot {
        let axTitle = axFrontWindowTitle(pid: pid)
        let (cgTitle, cgWindowID) = cgFrontWindowInfo(pid: pid)
        let title = axTitle.isEmpty ? cgTitle : axTitle
        return WindowSnapshot(pid: pid, windowTitle: title, windowID: cgWindowID)
    }

    private func axFrontWindowTitle(pid: pid_t) -> String {
        guard AXIsProcessTrusted() else { return "" }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.15)

        var windowRef: CFTypeRef?
        let gotFocused = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success
        if !gotFocused || windowRef == nil {
            _ = AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &windowRef)
        }
        if windowRef == nil {
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement],
               let first = windows.first {
                windowRef = first
            }
        }
        guard let ref = windowRef, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return "" }
        let windowElement = ref as! AXUIElement
        var titleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(windowElement, kAXTitleAttribute as CFString, &titleRef) == .success,
           let title = titleRef as? String {
            return title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private func cgFrontWindowInfo(pid: pid_t) -> (title: String, windowID: CGWindowID) {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return ("", 0)
        }
        for row in rows {
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width >= 80, rect.height >= 50 else {
                continue
            }
            let title = (row[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let windowID = row[kCGWindowNumber as String] as? CGWindowID ?? 0
            return (title, windowID)
        }
        return ("", 0)
    }

    private func hasWindowChanged(from baseline: WindowSnapshot?, to current: WindowSnapshot) -> Bool {
        guard let baseline else { return false }
        if current.pid != baseline.pid {
            return true
        }
        if !baseline.windowTitle.isEmpty && !current.windowTitle.isEmpty && current.windowTitle != baseline.windowTitle {
            return true
        }
        if current.windowID != 0 && baseline.windowID != 0 && current.windowID != baseline.windowID {
            return true
        }
        return false
    }
}
