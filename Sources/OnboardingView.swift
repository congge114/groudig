import AVFoundation
import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI

@MainActor
final class OnboardingModel: ObservableObject {
    @Published var accessibility: Bool
    @Published var screenRecording: Bool
    @Published var microphone: String
    @Published var activeStep: Int

    var isMicrophoneGranted: Bool {
        microphone == "authorized"
    }

    var allPermissionsGranted: Bool {
        accessibility && screenRecording && isMicrophoneGranted
    }

    var grantedCount: Int {
        (accessibility ? 1 : 0) + (screenRecording ? 1 : 0) + (isMicrophoneGranted ? 1 : 0)
    }

    init(
        accessibility: Bool = AXIsProcessTrusted(),
        screenRecording: Bool = CGPreflightScreenCaptureAccess(),
        microphone: String = AppReadinessRecord.microphoneStatusString(
            AVCaptureDevice.authorizationStatus(for: .audio)
        )
    ) {
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.microphone = microphone
        self.activeStep = Self.nextActiveStep(
            accessibility: accessibility,
            screenRecording: screenRecording,
            microphone: microphone
        )
    }

    static func nextActiveStep(
        accessibility: Bool,
        screenRecording: Bool,
        microphone: String
    ) -> Int {
        if !accessibility { return 0 }
        if !screenRecording { return 1 }
        if microphone != "authorized" { return 2 }
        return 3
    }

    func refresh(heReady: Bool = false) {
        let record = AppReadinessRecord.current(heReady: heReady)
        let nextStep = Self.nextActiveStep(
            accessibility: record.accessibility,
            screenRecording: record.screenRecording,
            microphone: record.microphone
        )

        if accessibility != record.accessibility {
            accessibility = record.accessibility
        }
        if screenRecording != record.screenRecording {
            screenRecording = record.screenRecording
        }
        if microphone != record.microphone {
            microphone = record.microphone
        }
        if activeStep != nextStep {
            activeStep = nextStep
        }

        AppReadinessRecord.write(record)
    }

    func openAccessibilitySettings() {
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
        openPrivacyPane("Privacy_Accessibility")
    }

    func openScreenRecordingSettings() {
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        openPrivacyPane("Privacy_ScreenCapture")
    }

    func requestOrOpenMicrophone() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
            return
        }
        openPrivacyPane("Privacy_Microphone")
    }

    private func openPrivacyPane(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()

    private let model = OnboardingModel()
    private var window: NSWindow?
    private var pollTask: Task<Void, Never>?
    private var heReadyProvider: () -> Bool = { false }
    private var onCompleteHandler: (() -> Void)?

    var isShowing: Bool {
        window?.isVisible == true
    }

    private override init() {
        super.init()
    }

    func show(
        heReady: @escaping () -> Bool = { false },
        onComplete: (() -> Void)? = nil
    ) {
        heReadyProvider = heReady
        onCompleteHandler = onComplete

        let win = ensureWindow()
        model.refresh(heReady: heReadyProvider())
        startPolling()

        NSApp.activate(ignoringOtherApps: true)
        win.center()
        win.makeKeyAndOrderFront(nil)
    }

    func close() {
        stopPolling()
        window?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        stopPolling()
    }

    private func ensureWindow() -> NSWindow {
        if let existing = window {
            return existing
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 470),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "欢迎使用 Groudig"
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.12, alpha: 1.0)
        win.delegate = self

        let rootView = OnboardingRootView(
            model: model,
            onLater: { [weak self] in
                self?.close()
            },
            onComplete: { [weak self] in
                OnboardingStore.setCompleted(true)
                self?.close()
                self?.onCompleteHandler?()
            }
        )
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        win.contentView = host
        win.center()

        window = win
        return win
    }

    private func startPolling() {
        stopPolling()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled, let self, self.isShowing else { break }
                self.model.refresh(heReady: self.heReadyProvider())
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }
}

struct OnboardingRootView: View {
    @ObservedObject var model: OnboardingModel
    let onLater: (() -> Void)?
    let onComplete: () -> Void

    init(
        model: OnboardingModel,
        onLater: (() -> Void)? = nil,
        onComplete: @escaping () -> Void
    ) {
        self.model = model
        self.onLater = onLater
        self.onComplete = onComplete
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            headerSection

            VStack(spacing: 10) {
                stepCard(
                    stepIndex: 0,
                    symbol: "hand.raised.fingers.spread",
                    title: "辅助功能",
                    detail: "允许 Groudig 识别窗口控件并在需要时安全执行点击与快捷键。",
                    granted: model.accessibility,
                    statusText: model.accessibility ? "已开启" : "未开启",
                    actionTitle: "去开启",
                    action: { model.openAccessibilitySettings() }
                )

                stepCard(
                    stepIndex: 1,
                    symbol: "rectangle.dashed.badge.record",
                    title: "屏幕录制",
                    detail: "仅在需要查看当前界面时截取目标窗口，绝不上传无关画面。",
                    granted: model.screenRecording,
                    statusText: model.screenRecording ? "已开启" : "未开启",
                    actionTitle: "去开启",
                    action: { model.openScreenRecordingSettings() }
                )

                stepCard(
                    stepIndex: 2,
                    symbol: "mic.fill",
                    title: "麦克风",
                    detail: "支持语音随时呼出指令与自然对话，随时可一键闭麦切换文字模式。",
                    granted: model.isMicrophoneGranted,
                    statusText: microphoneStatusLabel,
                    actionTitle: "去开启",
                    action: { model.requestOrOpenMicrophone() }
                )
            }

            statusFootnote

            Spacer(minLength: 4)

            footerSection
        }
        .padding(.horizontal, 24)
        .padding(.top, 30)
        .padding(.bottom, 22)
        .frame(width: 500, height: 470)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.09, green: 0.11, blue: 0.16),
                    Color(red: 0.06, green: 0.07, blue: 0.10)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .preferredColorScheme(.dark)
    }

    private var microphoneStatusLabel: String {
        switch model.microphone {
        case "authorized":
            return "已开启"
        case "denied", "restricted":
            return "已拒绝"
        default:
            return "未开启"
        }
    }

    private var headerSection: some View {
        HStack(spacing: 14) {
            VoiceOrb(
                size: 46,
                active: model.allPermissionsGranted,
                power: 0,
                state: model.allPermissionsGranted ? .listening : .idle
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("欢迎使用 Groudig")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.95))

                    if model.allPermissionsGranted {
                        Text("全部就绪")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.mint)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.mint.opacity(0.16)))
                    }
                }

                Text(
                    model.allPermissionsGranted
                        ? "3 项系统权限均已开启，现在即可开始自然语音与桌面协作。"
                        : "请按顺序开启以下 3 项系统权限（已完成 \(model.grantedCount)/3），授权后会自动推进。"
                )
                .font(.system(size: 12.5))
                .foregroundStyle(Color.white.opacity(0.62))
                .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }

    private func stepCard(
        stepIndex: Int,
        symbol: String,
        title: String,
        detail: String,
        granted: Bool,
        statusText: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        let isFocused = !granted && model.activeStep == stepIndex
        let statusColor: Color = granted ? Color.mint : Color(red: 1.0, green: 0.72, blue: 0.24)
        let borderColor: Color = granted
            ? Color.mint.opacity(0.24)
            : (isFocused ? Color.cyan.opacity(0.55) : Color.white.opacity(0.10))
        let fillColor: Color = isFocused
            ? Color.cyan.opacity(0.08)
            : Color.white.opacity(0.05)

        return HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(granted ? Color.mint.opacity(0.16) : (isFocused ? Color.cyan.opacity(0.18) : Color.white.opacity(0.07)))
                    .frame(width: 36, height: 36)
                Image(systemName: granted ? "checkmark" : symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(granted ? Color.mint : (isFocused ? Color.cyan : Color.white.opacity(0.72)))
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text("\(stepIndex + 1). \(title)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.94))

                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                        Text(statusText)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(statusColor)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(statusColor.opacity(0.14)))
                }

                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.white.opacity(0.58))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            if !granted {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isFocused ? Color.black : Color.white.opacity(0.88))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule().fill(isFocused ? Color.cyan : Color.white.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("去开启\(title)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(fillColor))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isFocused ? 1.1 : 0.75)
                .allowsHitTesting(false)
        )
        .animation(.easeInOut(duration: 0.18), value: model.activeStep)
    }

    private var statusFootnote: some View {
        Text("提示：如在系统设置列表中未看到 Groudig，可点击「＋」手动添加；开启屏幕录制后如系统提示重启，重新打开即可生效。")
            .font(.system(size: 11))
            .foregroundStyle(Color.white.opacity(0.45))
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button {
                onLater?()
            } label: {
                Text("稍后再说")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7))
            }
            .buttonStyle(.plain)

            Spacer()

            Button(action: onComplete) {
                HStack(spacing: 6) {
                    Text("开始使用 Groudig")
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: "arrow.right")
                        .font(.system(size: 11.5, weight: .bold))
                }
                .foregroundStyle(model.allPermissionsGranted ? Color.black : Color.white.opacity(0.92))
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(
                    Capsule().fill(
                        model.allPermissionsGranted
                            ? Color.cyan
                            : Color.white.opacity(0.16)
                    )
                )
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
        }
    }
}
