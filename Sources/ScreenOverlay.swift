import AppKit
import AVFoundation
import SwiftUI

struct ScreenAnnotationItem: Identifiable, Equatable {
    let id = UUID()
    let rect: CGRect // Cocoa screen coordinates
    let label: String
    let circle: Bool
}

private struct RippleItem: Identifiable {
    let id = UUID()
    let point: CGPoint // Cocoa screen coordinates
    let secondary: Bool
}

private struct DragTrail {
    let start: CGPoint // Cocoa screen coordinates
    let current: CGPoint // Cocoa screen coordinates
}

private struct MotionSample {
    let point: CGPoint // Cocoa screen coordinates
    let time: Double
}

@MainActor
private final class OverlayState: ObservableObject {
    @Published var annotations: [ScreenAnnotationItem] = []
    @Published var ripples: [RippleItem] = []
    @Published var dragTrail: DragTrail?
    @Published var cursorTrail: [MotionSample] = []
    @Published var screenFrame: CGRect = .zero
    @Published var pulse = false
}

@MainActor
private final class RippleAnim: ObservableObject {
    @Published var expanded = false
}

private struct OverlayCanvasView: View {
    @ObservedObject var state: OverlayState

    private func localPoint(_ cocoa: CGPoint) -> CGPoint {
        CGPoint(
            x: cocoa.x - state.screenFrame.minX,
            y: state.screenFrame.maxY - cocoa.y
        )
    }

    private func localRect(_ cocoa: CGRect) -> CGRect {
        CGRect(
            x: cocoa.minX - state.screenFrame.minX,
            y: state.screenFrame.maxY - cocoa.maxY,
            width: cocoa.width,
            height: cocoa.height
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(state.annotations) { item in
                let r = localRect(item.rect)
                let labelAbove = r.minY > 44
                ZStack(alignment: .topLeading) {
                    if item.circle {
                        let d = max(r.width, r.height)
                        Circle()
                            .fill(Color.cyan.opacity(0.14))
                            .overlay(
                                Circle()
                                    .stroke(
                                        LinearGradient(colors: [Color.cyan, Color.blue], startPoint: .topLeading, endPoint: .bottomTrailing),
                                        lineWidth: state.pulse ? 3.2 : 2.2
                                    )
                            )
                            .shadow(color: Color.cyan.opacity(0.65), radius: state.pulse ? 10 : 4)
                            .frame(width: d, height: d)
                            .position(x: r.midX, y: r.midY)
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.cyan.opacity(0.12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(
                                        LinearGradient(colors: [Color.cyan, Color.blue], startPoint: .topLeading, endPoint: .bottomTrailing),
                                        lineWidth: state.pulse ? 3.2 : 2.2
                                    )
                            )
                            .shadow(color: Color.cyan.opacity(0.6), radius: state.pulse ? 10 : 4)
                            .frame(width: r.width, height: r.height)
                            .position(x: r.midX, y: r.midY)
                    }

                    if !item.label.isEmpty {
                        Text(item.label)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Capsule()
                                    .fill(Color(red: 0.07, green: 0.14, blue: 0.28).opacity(0.92))
                                    .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.85), lineWidth: 1.1))
                            )
                            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                            .position(
                                x: min(max(r.midX, 90), max(90, state.screenFrame.width - 90)),
                                y: labelAbove ? r.minY - 22 : r.maxY + 22
                            )
                    }
                }
            }

            if state.cursorTrail.count >= 2 {
                let pts = state.cursorTrail.map { localPoint($0.point) }
                // Soft outer Skydive cyan-blue aura ribbon
                Path { path in
                    path.move(to: pts[0])
                    for p in pts.dropFirst() { path.addLine(to: p) }
                }
                .stroke(
                    LinearGradient(
                        colors: [Color.cyan.opacity(0.0), Color.cyan.opacity(0.36), Color.blue.opacity(0.72)],
                        startPoint: .init(x: pts.first!.x / max(1, state.screenFrame.width), y: pts.first!.y / max(1, state.screenFrame.height)),
                        endPoint: .init(x: pts.last!.x / max(1, state.screenFrame.width), y: pts.last!.y / max(1, state.screenFrame.height))
                    ),
                    style: StrokeStyle(lineWidth: 8.5, lineCap: .round, lineJoin: .round)
                )
                .blur(radius: 4.5)
                // Crisp inner luminous core
                Path { path in
                    path.move(to: pts[0])
                    for p in pts.dropFirst() { path.addLine(to: p) }
                }
                .stroke(
                    LinearGradient(
                        colors: [Color.cyan.opacity(0.0), Color.white.opacity(0.55), Color.cyan.opacity(0.95)],
                        startPoint: .init(x: pts.first!.x / max(1, state.screenFrame.width), y: pts.first!.y / max(1, state.screenFrame.height)),
                        endPoint: .init(x: pts.last!.x / max(1, state.screenFrame.width), y: pts.last!.y / max(1, state.screenFrame.height))
                    ),
                    style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
                )
            }

            if let trail = state.dragTrail {
                let s = localPoint(trail.start)
                let c = localPoint(trail.current)
                Path { path in
                    path.move(to: s)
                    path.addLine(to: c)
                }
                .stroke(
                    LinearGradient(colors: [Color.cyan.opacity(0.35), Color.blue.opacity(0.85)], startPoint: .leading, endPoint: .trailing),
                    style: StrokeStyle(lineWidth: 3.0, lineCap: .round, dash: [6, 5])
                )
                Circle()
                    .fill(Color.cyan.opacity(0.75))
                    .frame(width: 9, height: 9)
                    .position(x: s.x, y: s.y)
            }

            ForEach(state.ripples) { ripple in
                let p = localPoint(ripple.point)
                ClickRippleView(secondary: ripple.secondary)
                    .position(x: p.x, y: p.y)
            }
        }
        .frame(width: state.screenFrame.width, height: state.screenFrame.height)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                state.pulse = true
            }
        }
    }
}

private struct ClickRippleView: View {
    let secondary: Bool
    @StateObject private var anim = RippleAnim()
    var body: some View {
        let ringColor = secondary ? Color.indigo : Color.cyan
        let coreColor = secondary ? Color.purple : Color.blue
        ZStack {
            Circle()
                .stroke(ringColor.opacity(anim.expanded ? 0 : 0.92), lineWidth: anim.expanded ? 1.2 : 3.0)
                .frame(width: anim.expanded ? 54 : 12, height: anim.expanded ? 54 : 12)
            Circle()
                .fill(coreColor.opacity(anim.expanded ? 0 : 0.45))
                .frame(width: anim.expanded ? 24 : 8, height: anim.expanded ? 24 : 8)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.42)) {
                anim.expanded = true
            }
        }
    }
}

@MainActor
final class ScreenAnnotator: NSPanel {
    static let shared = ScreenAnnotator()
    private let state = OverlayState()
    private var clearTask: Task<Void, Never>?
    private var trailDecayTask: Task<Void, Never>?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        let rect = NSScreen.screens.first?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        super.init(contentRect: rect, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        level = .statusBar
        ignoresMouseEvents = true
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        state.screenFrame = rect
        let host = NSHostingView(rootView: OverlayCanvasView(state: state))
        host.sizingOptions = []
        contentView = host
    }

    private func syncScreen() {
        let target = NSScreen.screens.first?.frame ?? frame
        if state.screenFrame != target || frame != target {
            state.screenFrame = target
            setFrame(target, display: false)
        }
    }

    func showAnnotations(_ items: [ScreenAnnotationItem], duration: Double = 9.0) {
        clearTask?.cancel()
        clearTask = nil
        syncScreen()
        state.annotations = items
        guard !items.isEmpty else {
            hideIfIdle()
            return
        }
        orderFrontRegardless()
        if duration > 0 {
            clearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(duration * 1e9))
                guard !Task.isCancelled else { return }
                self?.clearAnnotations()
            }
        }
    }

    func clearAnnotations() {
        clearTask?.cancel()
        clearTask = nil
        state.annotations = []
        hideIfIdle()
    }

    func showRipple(at cocoaPoint: CGPoint, secondary: Bool = false) {
        syncScreen()
        let item = RippleItem(point: cocoaPoint, secondary: secondary)
        state.ripples.append(item)
        orderFrontRegardless()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 460_000_000)
            self?.state.ripples.removeAll { $0.id == item.id }
            self?.hideIfIdle()
        }
    }

    func updateDragTrail(from start: CGPoint, to current: CGPoint) {
        syncScreen()
        state.dragTrail = DragTrail(start: start, current: current)
        orderFrontRegardless()
    }

    func appendCursorTrail(_ cocoaPoint: CGPoint) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        syncScreen()
        let t = now()
        state.cursorTrail.append(MotionSample(point: cocoaPoint, time: t))
        if state.cursorTrail.count > 18 {
            state.cursorTrail.removeFirst(state.cursorTrail.count - 18)
        }
        orderFrontRegardless()
        if trailDecayTask == nil {
            trailDecayTask = Task { @MainActor [weak self] in
                while let self, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 24_000_000)
                    let cutoff = now() - 0.22
                    self.state.cursorTrail.removeAll { $0.time < cutoff }
                    if self.state.cursorTrail.isEmpty {
                        self.trailDecayTask = nil
                        self.hideIfIdle()
                        return
                    }
                }
            }
        }
    }

    func clearCursorTrail() {
        trailDecayTask?.cancel()
        trailDecayTask = nil
        if !state.cursorTrail.isEmpty {
            state.cursorTrail = []
            hideIfIdle()
        }
    }

    func clearDragTrail() {
        guard state.dragTrail != nil else { return }
        state.dragTrail = nil
        hideIfIdle()
    }

    private func hideIfIdle() {
        if state.annotations.isEmpty && state.ripples.isEmpty && state.dragTrail == nil && state.cursorTrail.isEmpty {
            orderOut(nil)
        }
    }
}

// MARK: - Global Kill Switch, Hotkeys & Hardware Mouse Takeover Guard

@MainActor
final class GlobalHotkeys {
    static let shared = GlobalHotkeys()

    var onEmergencyStop: (() -> Void)?
    var onToggleListening: (() -> Void)?
    var onToggleCommandBar: (() -> Void)?
    static let syntheticTag: Int64 = 0x47524F55444947
    private var automationPID: pid_t?
    private var entireDisplay = false
    private var onTakeover: (() -> Void)?

    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastEscTime = 0.0

    func start() {
        guard globalKeyMonitor == nil else { return }
        let inputs: NSEvent.EventTypeMask = [.keyDown,.leftMouseDown,.rightMouseDown,.otherMouseDown,
                                             .leftMouseDragged,.rightMouseDragged,.otherMouseDragged,.scrollWheel]
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: inputs) { [weak self] event in
            // NSEvent monitors run on the main thread. Do not queue a delayed
            // cancellation behind the next mouse-down, or block the user's event.
            MainActor.assumeIsolated {self?.observe(event)}
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if self?.handleKey(event, isLocal: true) == true { return nil }
            return event
        }
    }

    func setAutomating(_ active: Bool, app: NSRunningApplication? = nil, fullScreen: Bool = false,
                       onConflict: (() -> Void)? = nil) {
        automationPID = active ? app?.processIdentifier : nil
        entireDisplay = active && fullScreen
        onTakeover = active ? onConflict : nil
    }

    func observe(_ event: NSEvent) {
        let cg = event.cgEvent
        guard cg?.getIntegerValueField(.eventSourceUserData) != Self.syntheticTag,
              cg?.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else {return}
        if event.type == .keyDown, handleKey(event,isLocal:false) {return}
        guard let onTakeover, event.type != .mouseMoved else {return}
        var pid = pid_t(truncatingIfNeeded: cg?.getIntegerValueField(.eventTargetUnixProcessID) ?? 0)
        if pid <= 0 && event.type != .keyDown, let point = cg?.location {
            pid = DesktopEngine.shared.resolveTargetWindow(at:point)?.pid ?? 0
        }
        if pid <= 0 {pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0}
        guard entireDisplay || pid == automationPID else {return}
        setAutomating(false)
        onTakeover()
    }

    @discardableResult
    private func handleKey(_ event: NSEvent, isLocal: Bool) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])

        // Double-Escape within 450ms: instant emergency stop from anywhere.
        if event.keyCode == 53 && mods.isEmpty {
            let t = now()
            if t - lastEscTime <= 0.45 {
                lastEscTime = 0
                onEmergencyStop?()
                return isLocal
            }
            lastEscTime = t
            return false
        }

        // Control+Space: toggle listening (matches Skydive invocation shortcut).
        if event.keyCode == 49 && mods == .control {
            onToggleListening?()
            return true
        }

        // Command+Shift+K (global) or Command+K (local): toggle quick text command bar.
        if event.keyCode == 40 && (mods == [.command, .shift] || (isLocal && mods == .command)) {
            onToggleCommandBar?()
            return true
        }
        return false
    }
}

// MARK: - Natural Clause-Queued Native TTS with Anti-Echo & Barge-In Coordination

@MainActor
final class VoiceSpeaker {
    static let shared = VoiceSpeaker()
    private static let enabledKey = "GroudigSpeakReplies"

    private let queue = SentenceSpeechQueue()
    private(set) var isSpeaking = false
    var onSpeakingChanged: ((Bool) -> Void)?

    var activeVoiceName: String {
        NaturalVoiceSelector.bestVoiceLabel()
    }

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            if !newValue { stop() }
        }
    }

    init() {
        queue.voiceProvider = {
            NaturalVoiceSelector.bestChineseVoice()
        }
        queue.onSpeakingChanged = { [weak self] speaking in
            guard let self else { return }
            if self.isSpeaking != speaking {
                self.isSpeaking = speaking
                self.onSpeakingChanged?(speaking)
            }
        }
    }

    func speak(_ text: String) {
        guard enabled else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 600 else { return }
        let voice = NaturalVoiceSelector.bestChineseVoice()
        queue.voiceProvider = { voice }
        queue.rateOverride = NaturalVoiceSelector.tunedRate(for: voice)
        queue.pitchOverride = NaturalVoiceSelector.tunedPitch(for: voice)
        queue.enqueue(clean, interrupt: true)
    }

    func stop() {
        queue.stop()
        if isSpeaking {
            isSpeaking = false
            onSpeakingChanged?(false)
        }
    }
}
