import AppKit
import ApplicationServices
import ScreenCaptureKit

enum MouseActionButton: String {
    case left, right
}

struct DesktopHit {
    let node: AXUIElement
    let label: String
    let role: String
    let cocoaCenter: CGPoint
    let cgCenter: CGPoint
}

struct DesktopSnapshot {
    let app: NSRunningApplication?
    let appName: String
    let windowTitle: String
    let windowID: CGWindowID?
    let cgRect: CGRect
    let isFullScreen: Bool
    let cgImage: CGImage
    let imageWidth: Int
    let imageHeight: Int
    let imageData: Data
    let mimeType: String
    let points: [[Int]]
    let controlSummary: [String]
    let hits: [DesktopHit]
    let visibleApps: [String]
    var sampleWindow: (@MainActor () async throws -> CGImage)? = nil

    private static func primaryMaxY() -> CGFloat {
        if let primary = NSScreen.screens.first(where: { abs($0.frame.origin.x) < 0.5 && abs($0.frame.origin.y) < 0.5 }) ?? NSScreen.screens.first {
            return primary.frame.maxY
        }
        return CGDisplayBounds(CGMainDisplayID()).height
    }

    func cgPoint(normX: Int, normY: Int) -> CGPoint {
        let fx = CGFloat(min(1000, max(0, normX))) / 1000.0
        let fy = CGFloat(min(1000, max(0, normY))) / 1000.0
        return CGPoint(x: cgRect.minX + cgRect.width * fx, y: cgRect.minY + cgRect.height * fy)
    }

    func cocoaPoint(normX: Int, normY: Int) -> CGPoint {
        let cg = cgPoint(normX: normX, normY: normY)
        return CGPoint(x: cg.x, y: Self.primaryMaxY() - cg.y)
    }

    func cocoaRect(normX: Int, normY: Int, normW: Int, normH: Int) -> CGRect {
        let primaryMaxY = Self.primaryMaxY()
        let x = cgRect.minX + cgRect.width * CGFloat(min(1000, max(0, normX))) / 1000.0
        let topCG = cgRect.minY + cgRect.height * CGFloat(min(1000, max(0, normY))) / 1000.0
        let w = max(24, cgRect.width * CGFloat(min(1000, max(12, normW))) / 1000.0)
        let h = max(24, cgRect.height * CGFloat(min(1000, max(12, normH))) / 1000.0)
        return CGRect(x: x, y: primaryMaxY - topCG - h, width: w, height: h)
    }
}

/// Only the last local sample is retained. No model calls, encoding, AX tree
/// traversal or display capture inside the tracking loop.
@MainActor
final class WindowTracker {
    struct Sample {
        let windowID: CGWindowID
        let pid: pid_t
        let bounds: CGRect
        let title: String
        let captured: Double
        let image: CGImage
    }

    private var task: Task<Void,Never>?
    private(set) var latest: Sample?
    private var revision = 0

    func stop() {
        revision += 1
        task?.cancel()
        task = nil
    }

    func start(_ frame: DesktopSnapshot) {
        stop()
        latest = nil
        guard frame.sampleWindow != nil else {return}
        let token = revision
        task = Task { @MainActor [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 165_000_000)
                    guard let self, self.revision == token else {return}
                    _ = try await self.sample(frame)
                }
            } catch {return}
        }
    }

    func sample(_ frame: DesktopSnapshot) async throws -> CGImage? {
        guard let read = frame.sampleWindow, let id = frame.windowID, let app = frame.app else {return nil}
        let token = revision
        let image = try await read()
        try Task.checkCancellation()
        guard revision == token else {throw CancellationError()}
        latest = Sample(windowID:id, pid:app.processIdentifier, bounds:frame.cgRect,
                        title:frame.windowTitle, captured:now(), image:image)
        return image
    }

    /// Check the endpoint again even if He responded before the first timer tick.
    func changed(_ frame: DesktopSnapshot, near region: CGRect?) async throws -> Bool {
        stop()
        guard frame.sampleWindow != nil else {return false}
        let image: CGImage
        if let last = latest, last.windowID == frame.windowID, last.pid == frame.app?.processIdentifier,
           last.bounds == frame.cgRect, last.title == frame.windowTitle, now()-last.captured < 0.09 {
            image = last.image
        } else {
            guard let next = try await sample(frame) else {return true}
            image = next
        }
        guard let a = FrameMonitor.fingerprint(of:frame.cgImage),
              let b = FrameMonitor.fingerprint(of:image) else {return true}
        if let region {
            return FrameMonitor.diffScore(from:a,to:b) >= 0.10 ||
                FrameMonitor.regionDiffScore(from:a,to:b,normRect:region) >= 0.045
        }
        return FrameMonitor.isMeaningfulChange(from:a,to:b)
    }
}

enum SafetyGuard {
    private static let sensitiveTerms = [
        "付款", "支付", "转账", "下单", "购买", "结账", "确认支付", "立即支付",
        "删除", "永久删除", "清空", "移除", "卸载", "格式化", "抹掉", "注销",
        "发送邮件", "确认发送", "提交订单", "密码", "解锁钥匙串",
        "pay", "purchase", "checkout", "transfer", "delete", "erase", "uninstall", "format", "password"
    ]

    static func riskReason(action: String, detail: String) -> String? {
        let lower = detail.lowercased()
        for term in sensitiveTerms {
            if lower.contains(term) {
                return "涉及敏感操作（\(term)）"
            }
        }
        if action == "hotkey" {
            let norm = lower.replacingOccurrences(of: " ", with: "")
            if norm == "cmd+q" || norm == "command+q" || norm == "cmd+shift+backspace" || norm == "cmd+shift+delete" {
                return "涉及高风险快捷键（\(detail)）"
            }
        }
        return nil
    }
}

@MainActor
final class DesktopEngine {
    static let shared = DesktopEngine()

    private let interactiveRoles: [String: String] = [
        "AXButton": "btn",
        "AXRadioButton": "radio",
        "AXCheckBox": "chk",
        "AXLink": "link",
        "AXPopUpButton": "pop",
        "AXMenuButton": "menu",
        "AXMenuItem": "item",
        "AXDisclosureTriangle": "fold",
        "AXTextField": "input",
        "AXTextArea": "text",
        "AXSearchField": "search",
        "AXComboBox": "combo",
        "AXTabButton": "tab",
        "AXSlider": "slider"
    ]

    private func attr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func label(for node: AXUIElement) -> String? {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXValueAttribute, kAXIdentifierAttribute] {
            if let s = attr(node, key) as? String {
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    return String(clean.prefix(32))
                }
            }
        }
        return nil
    }

    private func cocoaCenter(of node: AXUIElement) -> (cocoa: CGPoint, cg: CGPoint)? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let pos = attr(node, kAXPositionAttribute),
              let rect = attr(node, kAXSizeAttribute),
              CFGetTypeID(pos) == AXValueGetTypeID(),
              CFGetTypeID(rect) == AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue, .cgPoint, &origin),
              AXValueGetValue(rect as! AXValue, .cgSize, &size),
              size.width > 2, size.height > 2 else { return nil }
        if let enabled = attr(node, kAXEnabledAttribute) as? Bool, !enabled { return nil }
        let cg = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        let cocoa = Self.cocoaPoint(fromCG: cg)
        return (cocoa, cg)
    }

    /// Primary display's Cocoa `frame.maxY` (origin `(0,0)` screen, always `NSScreen.screens.first`),
    /// which is the exact Y-axis pivot between Cocoa (bottom-left) and CG/WindowServer (top-left) across ALL displays.
    static var primaryDisplayMaxY: CGFloat {
        if let primary = NSScreen.screens.first(where: { abs($0.frame.origin.x) < 0.5 && abs($0.frame.origin.y) < 0.5 }) ?? NSScreen.screens.first {
            return primary.frame.maxY
        }
        return CGDisplayBounds(CGMainDisplayID()).height
    }

    static func cocoaPoint(fromCG p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: primaryDisplayMaxY - p.y)
    }

    static func cgPoint(fromCocoa p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: primaryDisplayMaxY - p.y)
    }

    static func cocoaRect(fromCG r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryDisplayMaxY - r.maxY, width: r.width, height: r.height)
    }

    static func cgRect(fromCocoa r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryDisplayMaxY - r.maxY, width: r.width, height: r.height)
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return CGDirectDisplayID(num.uint32Value)
    }

    static func screen(containingCG point: CGPoint) -> NSScreen? {
        let cocoa = cocoaPoint(fromCG: point)
        return NSScreen.screens.first { $0.frame.contains(cocoa) }
    }

    private static let webEngineBundlePrefixes: [String] = [
        "com.google.Chrome",
        "org.chromium.Chromium",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "company.thebrowser.Browser",
        "company.thebrowser.dia",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
        "com.apple.Safari",
        "org.mozilla.firefox",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf",
        "com.electron",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "notion.id",
        "com.figma.Desktop",
        "md.obsidian",
        "com.spotify.client",
        "com.linear",
        "com.tencent.xinWeChat",
        "com.tencent.qq",
        "com.alibaba.DingTalkMac",
        "com.electron.lark",
        "com.bytedance.feishu"
    ]

    /// Detects Chromium, Electron, or WebKit/browser apps where background `postToPid` clicks
    /// may occasionally need an atomic HID fallback if frame-diff reports zero UI change.
    static func isWebOrElectronApp(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        if let bid = app.bundleIdentifier?.lowercased() {
            if webEngineBundlePrefixes.contains(where: { bid.hasPrefix($0.lowercased()) }) {
                return true
            }
            if bid.contains("electron") || bid.contains("chromium") || bid.contains("cef") {
                return true
            }
        }
        if let bundleURL = app.bundleURL {
            let electronFramework = bundleURL.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
            if FileManager.default.fileExists(atPath: electronFramework.path) {
                return true
            }
        }
        return false
    }

    private func selectDisplay(
        from displays: [SCDisplay],
        windows: [SCWindow],
        targetApp: NSRunningApplication?,
        targetWindowRect: CGRect?
    ) -> SCDisplay? {
        guard !displays.isEmpty else { return nil }

        func bestDisplay(for rect: CGRect) -> SCDisplay? {
            var best: (display: SCDisplay, area: CGFloat)?
            for d in displays {
                let inter = d.frame.intersection(rect)
                if !inter.isNull && !inter.isEmpty {
                    let area = inter.width * inter.height
                    if best == nil || area > best!.area {
                        best = (d, area)
                    }
                }
            }
            if let best { return best.display }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            return displays.first { $0.frame.contains(center) }
        }

        // 1. Prefer the display containing the target app's focused/main window.
        if let targetWindowRect, let matched = bestDisplay(for: targetWindowRect) {
            return matched
        }
        if let pid = targetApp?.processIdentifier {
            let appWindows = windows.filter {
                $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width >= 120 && $0.frame.height >= 90
            }
            if let primaryWin = appWindows.first, let matched = bestDisplay(for: primaryWin.frame) {
                return matched
            }
        }

        // 2. Fall back to the display under the current mouse cursor.
        let mouseCG = Self.cgPoint(fromCocoa: NSEvent.mouseLocation)
        if let underMouse = displays.first(where: { $0.frame.contains(mouseCG) }) {
            return underMouse
        }

        // 3. Fall back to the active screen (`NSScreen.main`).
        if let mainScreen = NSScreen.main {
            if let mainID = Self.displayID(for: mainScreen),
               let matched = displays.first(where: { $0.displayID == mainID }) {
                return matched
            }
            let mainCG = Self.cgRect(fromCocoa: mainScreen.frame)
            if let matched = bestDisplay(for: mainCG) {
                return matched
            }
        }

        // 4. Finally fall back to the primary display.
        let primaryID = CGMainDisplayID()
        return displays.first { $0.displayID == primaryID } ?? displays.first
    }

    private func encodeImage(_ cgImage: CGImage) throws -> (Data, String) {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72]) {
            return (jpeg, "image/jpeg")
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            return (png, "image/png")
        }
        throw Problem("截图编码失败")
    }

    private func visibleAppNames() -> [String] {
        var names = [String]()
        let selfPID = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  app.processIdentifier != selfPID,
                  !app.isHidden,
                  let name = app.localizedName,
                  !names.contains(name) else { continue }
            names.append(name)
            if names.count >= 14 { break }
        }
        return names
    }

    func capture(preferredApp: NSRunningApplication? = nil, fullScreen: Bool = false, windowOnly: Bool = false, reusing sample: WindowTracker.Sample? = nil) async throws -> DesktopSnapshot {
        guard AXIsProcessTrusted() else { throw Problem("请允许 Groudig 使用辅助功能") }
        guard CGPreflightScreenCaptureAccess() || (!windowOnly && CGRequestScreenCaptureAccess()) else { throw Problem("请允许 Groudig 录制屏幕") }
        guard !NSScreen.screens.isEmpty else { throw Problem("无法读取显示器信息") }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        if preferredApp?.isTerminated == true {throw Problem("目标应用已退出，已停止操作")}
        let targetApp: NSRunningApplication? = {
            if let preferredApp, preferredApp.processIdentifier != selfPID, !preferredApp.isTerminated {
                return preferredApp
            }
            let front = NSWorkspace.shared.frontmostApplication
            if let front, front.processIdentifier != selfPID { return front }
            return nil
        }()

        if fullScreen, let targetApp, !targetApp.isActive {
            throw Problem("目标应用在后台，已停止全屏查看")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()

        // Inspect target app's focused/main window once so both single-window capture and multi-monitor full-screen display selection agree.
        var targetAXWindow: AXUIElement?
        var targetWindowRect: CGRect?
        if let app = targetApp {
            let pid = app.processIdentifier
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.35)
            let axWindowRef = attr(root, kAXFocusedWindowAttribute)
                ?? attr(root, kAXMainWindowAttribute)
                ?? (attr(root, kAXWindowsAttribute) as? [AXUIElement])?.first

            if let axWindowRef, CFGetTypeID(axWindowRef) == AXUIElementGetTypeID() {
                let axWin = axWindowRef as! AXUIElement
                targetAXWindow = axWin
                var origin = CGPoint.zero
                var extent = CGSize.zero
                if let pos = attr(axWin, kAXPositionAttribute),
                   let size = attr(axWin, kAXSizeAttribute),
                   CFGetTypeID(pos) == AXValueGetTypeID(),
                   CFGetTypeID(size) == AXValueGetTypeID(),
                   AXValueGetValue(pos as! AXValue, .cgPoint, &origin),
                   AXValueGetValue(size as! AXValue, .cgSize, &extent),
                   extent.width >= 120, extent.height >= 90 {
                    targetWindowRect = CGRect(origin: origin, size: extent)
                }
            }
        }

        // Try capturing focused application window when not forced to fullScreen.
        if !fullScreen, let app = targetApp, let axWin = targetAXWindow, let axRect = targetWindowRect {
            let pid = app.processIdentifier
            let matched = content.windows.first { w in
                w.owningApplication?.processID == pid && w.windowLayer == 0 &&
                abs(w.frame.minX - axRect.minX) < 6 && abs(w.frame.minY - axRect.minY) < 6 &&
                abs(w.frame.width - axRect.width) < 6 && abs(w.frame.height - axRect.height) < 6
            }

            if let w = matched {
                if windowOnly {
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier==pid,
                          PrivacyShield.shared.blockReason(app:app,windowTitle:w.title ?? "")==nil,
                          PrivacyShield.shared.blockReason(app:app,windowTitle:attr(axWin,kAXTitleAttribute) as? String ?? "")==nil
                    else {throw Problem("窗口已变化或受隐私保护")}
                }
                let (hits, points, summary) = try await harvestControls(in: axWin, bounds: w.frame)
                let config = SCStreamConfiguration()
                let scale = min(2.0, (windowOnly ? (hits.count <= 12 ? 768.0 : 1024.0) : 1360.0) / max(1, max(w.frame.width, w.frame.height)))
                config.width = max(1, Int(w.frame.width * scale))
                config.height = max(1, Int(w.frame.height * scale))
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                let filter = SCContentFilter(desktopIndependentWindow:w)
                let originalTitle = (attr(axWin,kAXTitleAttribute) as? String) ?? w.title ?? ""
                let read: @MainActor () async throws -> CGImage = { [weak self] in
                    guard let self, !app.isTerminated, !app.isHidden,
                          let row = self.windowInfo(w.windowID, pid:pid), row.rect == w.frame,
                          PrivacyShield.shared.blockReason(app:app,windowTitle:row.title) == nil
                    else {throw Problem("目标窗口已变化或受隐私保护")}
                    let image = try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
                    try Task.checkCancellation()
                    return image
                }
                let shot: CGImage
                if let sample, sample.pid == pid, sample.windowID == w.windowID, sample.bounds == w.frame,
                   sample.title == originalTitle, now()-sample.captured < 0.25,
                   sample.image.width == config.width, sample.image.height == config.height {
                    shot = sample.image
                } else {
                    shot = try await read()
                }
                try Task.checkCancellation()
                let (data, mime) = try encodeImage(shot)
                let title = (attr(axWin, kAXTitleAttribute) as? String) ?? w.title ?? ""
                guard PrivacyShield.shared.blockReason(app:app,windowTitle:title) == nil else {
                    throw Problem("当前窗口受隐私保护")
                }
                return DesktopSnapshot(
                    app: app,
                    appName: app.localizedName ?? "",
                    windowTitle: title,
                    windowID: w.windowID,
                    cgRect: w.frame,
                    isFullScreen: false,
                    cgImage: shot,
                    imageWidth: shot.width,
                    imageHeight: shot.height,
                    imageData: data,
                    mimeType: mime,
                    points: points,
                    controlSummary: summary,
                    hits: hits,
                    visibleApps: visibleAppNames(),
                    sampleWindow: read
                )
            }
        }

        guard !windowOnly, fullScreen || targetApp == nil else {
            throw Problem("未找到可核对的目标窗口，已停止查看")
        }
        // Full-screen capture on the actual display containing the target window (or mouse / active screen),
        // excluding Groudig's own overlays so the model sees a clean desktop.
        guard let display = selectDisplay(
            from: content.displays,
            windows: content.windows,
            targetApp: targetApp,
            targetWindowRect: targetWindowRect
        ) else { throw Problem("无法获取屏幕画面") }

        let excludedApps = content.applications.filter { $0.processID == selfPID }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        let config = SCStreamConfiguration()
        let scale = min(1.5, 1440.0 / max(1, max(CGFloat(display.width), CGFloat(display.height))))
        config.width = max(1, Int(CGFloat(display.width) * scale))
        config.height = max(1, Int(CGFloat(display.height) * scale))
        config.showsCursor = false

        let shot = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        let (data, mime) = try encodeImage(shot)

        // Also harvest controls from frontmost non-Groudig window into the selected display's CG coordinates.
        var hits = [DesktopHit]()
        var points = [[Int]]()
        var summary = [String]()
        var title = ""
        if let axWin = targetAXWindow {
            title = (attr(axWin, kAXTitleAttribute) as? String) ?? ""
            (hits, points, summary) = (try? await harvestControls(in: axWin, bounds: display.frame)) ?? ([], [], [])
        }

        return DesktopSnapshot(
            app: targetApp,
            appName: targetApp?.localizedName ?? "桌面",
            windowTitle: title,
            windowID: nil,
            cgRect: display.frame,
            isFullScreen: true,
            cgImage: shot,
            imageWidth: shot.width,
            imageHeight: shot.height,
            imageData: data,
            mimeType: mime,
            points: points,
            controlSummary: summary,
            hits: hits,
            visibleApps: visibleAppNames()
        )
    }

    private func harvestControls(in window: AXUIElement, bounds: CGRect) async throws -> ([DesktopHit], [[Int]], [String]) {
        var stack = [window]
        var hits = [DesktopHit]()
        var points = [[Int]]()
        var summary = [String]()
        var seen = 0
        while let node = stack.popLast(), seen < 1400, hits.count < 140 {
            seen += 1
            if seen % 35 == 0 {
                try Task.checkCancellation()
                await Task.yield()
            }
            if let children = attr(node, kAXChildrenAttribute) as? [AXUIElement] {
                stack += children.reversed()
            }
            guard let role = attr(node, kAXRoleAttribute) as? String,
                  let shortRole = interactiveRoles[role],
                  let pos = cocoaCenter(of: node) else { continue }
            guard bounds.contains(pos.cg) else { continue }
            let text = label(for: node) ?? ""
            let isInput = ["input", "text", "search", "combo"].contains(shortRole)
            guard !text.isEmpty || isInput else { continue }
            let nx = Int(round(1000.0 * (pos.cg.x - bounds.minX) / max(1, bounds.width)))
            let ny = Int(round(1000.0 * (pos.cg.y - bounds.minY) / max(1, bounds.height)))
            let idx = hits.count
            points.append([idx, nx, ny])
            let cleanLabel = text.isEmpty ? shortRole : text
            summary.append("\(idx):[\(shortRole)]\(cleanLabel)")
            hits.append(DesktopHit(node: node, label: cleanLabel, role: shortRole, cocoaCenter: pos.cocoa, cgCenter: pos.cg))
        }
        return (hits, points, summary)
    }

    // MARK: - Independent Virtual Cursor Delivery (Zero Hardware Mouse Warp)

    private var eventCounter: Int64 = 1000

    private func nextEventNumber() -> Int64 {
        eventCounter += 1
        return eventCounter
    }

    private func windowInfo(_ id: CGWindowID, pid: pid_t) -> (rect:CGRect,title:String)? {
        guard let row = (CGWindowListCopyWindowInfo(.optionIncludingWindow,id) as? [[String:Any]])?.first,
              row[kCGWindowOwnerPID as String] as? pid_t == pid,
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = row[kCGWindowBounds as String] as? [String:Any],
              let rect = CGRect(dictionaryRepresentation:bounds as CFDictionary) else {return nil}
        return (rect,row[kCGWindowName as String] as? String ?? "")
    }

    func resolveTargetWindow(
        at cgPoint: CGPoint,
        preferredApp: NSRunningApplication? = nil,
        preferredWindowID: CGWindowID? = nil
    ) -> (pid: pid_t, windowID: CGWindowID)? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for row in rows {
                guard let ownerPID = row[kCGWindowOwnerPID as String] as? pid_t,
                      ownerPID != selfPID,
                      let layer = row[kCGWindowLayer as String] as? Int,
                      (0...101).contains(layer),
                      let alpha = row[kCGWindowAlpha as String] as? Double,
                      alpha > 0.01,
                      let wid = row[kCGWindowNumber as String] as? CGWindowID,
                      let boundsDict = row[kCGWindowBounds as String] as? [String: Any],
                      let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      rect.width >= 8, rect.height >= 8,
                      rect.contains(cgPoint) else { continue }
                if let widWanted=preferredWindowID, wid != widWanted { continue }
                if let app=preferredApp, (app.isTerminated || ownerPID != app.processIdentifier) {continue}
                return (ownerPID,wid)
            }
        }
        return nil
    }

    static func parseModifierFlags(_ modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for raw in modifiers {
            let mod = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch mod {
            case "cmd", "command", "meta", "⌘": flags.insert(.maskCommand)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "opt", "option", "alt", "⌥": flags.insert(.maskAlternate)
            case "shift", "⇧": flags.insert(.maskShift)
            default: break
            }
        }
        return flags
    }

    // AppKit needs both the destination window number and a top-left local point.
    // This optional macOS symbol is unavailable on some systems. Never use global mouse events.
    private static let setLocalPoint: (@convention(c) (CGEvent, CGPoint) -> Void)? = {
        guard let sym=dlsym(UnsafeMutableRawPointer(bitPattern:-2),"CGEventSetWindowLocation") else {return nil}
        return unsafeBitCast(sym,to:(@convention(c)(CGEvent,CGPoint)->Void).self)
    }()
    private func route(_ event:CGEvent,windowID:CGWindowID,at p:CGPoint) throws {
        guard let setPoint=Self.setLocalPoint,
              let row=(CGWindowListCopyWindowInfo(.optionIncludingWindow,windowID) as? [[String:Any]])?.first,
              let bounds=row[kCGWindowBounds as String] as? [String:Any],
              let rect=CGRect(dictionaryRepresentation:bounds as CFDictionary) else {
            throw Problem("无法向目标窗口单独发送鼠标事件，已停止")
        }
        event.setIntegerValueField(.eventSourceUserData,value:GlobalHotkeys.syntheticTag)
        event.location=p
        setPoint(event,CGPoint(x:p.x-rect.minX,y:p.y-rect.minY))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer,value:Int64(windowID))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,value:Int64(windowID))
    }
    private func makeMouseEvent(
        type: CGEventType,
        at cgPoint: CGPoint,
        button: CGMouseButton,
        windowID: CGWindowID,
        clickState: Int64,
        eventNumber: Int64,
        flags: CGEventFlags = [],
        deltaX: Int64 = 0,
        deltaY: Int64 = 0
    ) throws -> CGEvent {
        guard let kind=NSEvent.EventType(rawValue:UInt(type.rawValue)),
              let ev=NSEvent.mouseEvent(with:kind,location:.zero,modifierFlags:[],timestamp:now(),
                  windowNumber:Int(windowID),context:nil,eventNumber:Int(eventNumber),clickCount:Int(clickState),
                  pressure:type == .leftMouseDown || type == .rightMouseDown ? 1:0)?.cgEvent else {
            throw Problem("无法创建独立鼠标事件")
        }
        try route(ev,windowID:windowID,at:cgPoint)
        ev.flags = flags
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        ev.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        if deltaX != 0 { ev.setIntegerValueField(.mouseEventDeltaX, value: deltaX) }
        if deltaY != 0 { ev.setIntegerValueField(.mouseEventDeltaY, value: deltaY) }
        return ev
    }

    func performClick(
        at cgPoint: CGPoint,
        app: NSRunningApplication?,
        hit: DesktopHit? = nil,
        windowID: CGWindowID? = nil,
        button: MouseActionButton = .left,
        clickCount: Int = 1,
        modifiers: [String] = [],
        label: String,
        stripFrame: NSRect
    ) async throws {
        try Task.checkCancellation()
        let cocoaPt = Self.cocoaPoint(fromCG: cgPoint)
        let isRight = button == .right
        let taps = max(1, min(3, clickCount))
        let modifierFlags = Self.parseModifierFlags(modifiers)

        ActionPointer.desktop.onStep?(label, 1, 1, cocoaPt)
        try await ActionPointer.desktop.glide(from: CGPoint(x: stripFrame.midX, y: stripFrame.minY), to: cocoaPt, label: label, pressed: false)
        try Task.checkCancellation()

        if let hit {
            guard let current=cocoaCenter(of:hit.node),hypot(current.cg.x-cgPoint.x,current.cg.y-cgPoint.y)<3 else {
                throw Problem("控件位置已变化，已停止点击")
            }
        }
        if let target = resolveTargetWindow(at: cgPoint, preferredApp: app, preferredWindowID: windowID) {
            ActionPointer.desktop.setBadge(label: label, pressed: true)
            ScreenAnnotator.shared.showRipple(at: cocoaPt, secondary: isRight)
            defer { ActionPointer.desktop.setBadge(label: label, pressed: false) }

            let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
            let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
            let cgButton: CGMouseButton = isRight ? .right : .left
            let moveNum = nextEventNumber()

            if let hover = try? makeMouseEvent(
                type: .mouseMoved,
                at: cgPoint,
                button: .left,
                windowID: target.windowID,
                clickState: 0,
                eventNumber: moveNum,
                flags: modifierFlags
            ) {
                hover.postToPid(target.pid)
            }
            try await Task.sleep(nanoseconds: 22_000_000)

            for tap in 1...taps {
                if tap > 1 {
                    ScreenAnnotator.shared.showRipple(at: cocoaPt, secondary: isRight)
                    ActionPointer.desktop.setBadge(label: label, pressed: true)
                }
                let evNum = nextEventNumber()
                let down = try makeMouseEvent(
                    type: downType,
                    at: cgPoint,
                    button: cgButton,
                    windowID: target.windowID,
                    clickState: Int64(tap),
                    eventNumber: evNum,
                    flags: modifierFlags
                )
                let up = try makeMouseEvent(
                    type: upType,
                    at: cgPoint,
                    button: cgButton,
                    windowID: target.windowID,
                    clickState: Int64(tap),
                    eventNumber: evNum,
                    flags: modifierFlags
                )
                try Task.checkCancellation()
                down.postToPid(target.pid)
                try? await Task.sleep(nanoseconds: 24_000_000)
                up.postToPid(target.pid)
                ActionPointer.desktop.setBadge(label: label, pressed: false)
                if tap < taps {
                    try await Task.sleep(nanoseconds: 46_000_000)
                }
            }
            try await Task.sleep(nanoseconds: 85_000_000)
            return
        }

        throw Problem("没有可验证的目标窗口，已停止点击")
    }

    /// Glides the blue virtual cursor to `cgPoint` and delivers background `mouseMoved` events via `postToPid`
    /// to trigger hover menus, popovers, and tooltips without moving the user's hardware mouse.
    func performHover(
        at cgPoint: CGPoint,
        app: NSRunningApplication?,
        windowID: CGWindowID? = nil,
        label: String,
        stripFrame: NSRect
    ) async throws {
        try Task.checkCancellation()
        let cocoaPt = Self.cocoaPoint(fromCG: cgPoint)
        ActionPointer.desktop.onStep?(label, 1, 1, cocoaPt)
        try await ActionPointer.desktop.glide(
            from: CGPoint(x: stripFrame.midX, y: stripFrame.minY),
            to: cocoaPt,
            label: label,
            pressed: false
        )
        try Task.checkCancellation()

        if let target = resolveTargetWindow(at: cgPoint, preferredApp: app, preferredWindowID: windowID) {
            let offsets: [(CGFloat, CGFloat, Int64, Int64)] = [
                (-6, -4, 0, 0),
                (-2, -1, 4, 3),
                (0, 0, 2, 1)
            ]
            for (ox, oy, dx, dy) in offsets {
                try Task.checkCancellation()
                let pt = CGPoint(x: cgPoint.x + ox, y: cgPoint.y + oy)
                if let move = try? makeMouseEvent(
                    type: .mouseMoved,
                    at: pt,
                    button: .left,
                    windowID: target.windowID,
                    clickState: 0,
                    eventNumber: nextEventNumber(),
                    deltaX: dx,
                    deltaY: dy
                ) {
                    move.postToPid(target.pid)
                }
                try await Task.sleep(nanoseconds: 18_000_000)
            }
        } else {throw Problem("未找到悬停窗口")}
        try await Task.sleep(nanoseconds: 160_000_000)
    }

    private static let topMenuAliases: [String: [String]] = [
        "file": ["文件"],
        "文件": ["file"],
        "edit": ["编辑"],
        "编辑": ["edit"],
        "view": ["显示", "视图"],
        "显示": ["view"],
        "视图": ["view"],
        "window": ["窗口"],
        "窗口": ["window"],
        "help": ["帮助"],
        "帮助": ["help"],
        "history": ["历史记录", "历史"],
        "历史记录": ["history"],
        "bookmarks": ["书签"],
        "书签": ["bookmarks"],
        "format": ["格式"],
        "格式": ["format"],
        "insert": ["插入"],
        "插入": ["insert"],
        "tools": ["工具"],
        "工具": ["tools"],
        "go": ["前往"],
        "前往": ["go"],
        "tab": ["标签页"],
        "标签页": ["tab"],
        "selection": ["选择"],
        "选择": ["selection"],
        "terminal": ["终端"],
        "终端": ["terminal"]
    ]

    private func normalizeMenuTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["...", "…", ":", "："] {
            while s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    private func matchMenuChild(
        in candidates: [AXUIElement],
        query: String,
        allowTopAliases: Bool
    ) -> (element: AXUIElement, title: String)? {
        let q = normalizeMenuTitle(query)
        guard !q.isEmpty else { return nil }
        let entries: [(element: AXUIElement, raw: String, norm: String)] = candidates.compactMap { el in
            guard let raw = attr(el, kAXTitleAttribute) as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (el, trimmed, normalizeMenuTitle(trimmed))
        }

        // 1. Exact match
        if let hit = entries.first(where: { $0.norm == q }) {
            return (hit.element, hit.raw)
        }
        // 2. Prefix match
        if let hit = entries.first(where: { $0.norm.hasPrefix(q) || (q.count >= 2 && q.hasPrefix($0.norm) && $0.norm.count >= 2) }) {
            return (hit.element, hit.raw)
        }
        // 3. Substring match
        if q.count >= 2, let hit = entries.first(where: { $0.norm.contains(q) }) {
            return (hit.element, hit.raw)
        }
        // 4. Bilingual top-level menu alias fallback
        if allowTopAliases, let aliases = Self.topMenuAliases[q] {
            for alias in aliases {
                let normAlias = normalizeMenuTitle(alias)
                if let hit = entries.first(where: { $0.norm == normAlias || $0.norm.hasPrefix(normAlias) }) {
                    return (hit.element, hit.raw)
                }
            }
        }
        return nil
    }

    private func submenuItems(of menuParent: AXUIElement) -> [AXUIElement] {
        guard let children = attr(menuParent, kAXChildrenAttribute) as? [AXUIElement] else { return [] }
        if let menu = children.first(where: { (attr($0, kAXRoleAttribute) as? String) == "AXMenu" }) {
            return (attr(menu, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        if let first = children.first, let nested = attr(first, kAXChildrenAttribute) as? [AXUIElement], !nested.isEmpty {
            return nested
        }
        return []
    }

    /// Walks `kAXMenuBarAttribute` of the target app (e.g. `["文件", "新建标签页"]` or `["File", "New Tab"]`)
    /// and triggers `kAXPressAction` on the leaf `AXMenuItem` completely in the background without moving the hardware mouse.
    func performMenuBar(app: NSRunningApplication?, path: [String]) async throws -> String {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw Problem("请允许 Groudig 使用辅助功能") }
        let segments = path.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !segments.isEmpty else { throw Problem("菜单路径不能为空") }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let targetApp: NSRunningApplication? = {
            guard let app,!app.isTerminated,app.processIdentifier != selfPID else {return nil}
            return app
        }()
        guard let targetApp else { throw Problem("未找到可操作菜单栏的目标应用") }

        let appElement = AXUIElementCreateApplication(targetApp.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.8)
        guard let menuBarRef = attr(appElement, kAXMenuBarAttribute),
              CFGetTypeID(menuBarRef) == AXUIElementGetTypeID() else {
            throw Problem("无法读取「\(targetApp.localizedName ?? "当前应用")」的菜单栏")
        }
        let menuBar = menuBarRef as! AXUIElement
        guard let topItems = attr(menuBar, kAXChildrenAttribute) as? [AXUIElement], !topItems.isEmpty else {
            throw Problem("当前应用菜单栏为空")
        }

        guard let topMatch = matchMenuChild(in: topItems, query: segments[0], allowTopAliases: true) else {
            throw Problem("未找到顶层菜单「\(segments[0])」")
        }

        var current = topMatch.element
        var matchedTrail = [topMatch.title]
        var openedForDiscovery = false

        for segment in segments.dropFirst() {
            try Task.checkCancellation()
            var items = submenuItems(of: current)
            if items.isEmpty {
                // Some dynamic/Electron menus populate children only after AXPress on the parent item.
                _ = AXUIElementPerformAction(current, kAXPressAction as CFString)
                openedForDiscovery = true
                try await Task.sleep(nanoseconds: 65_000_000)
                items = submenuItems(of: current)
            }
            guard let nextMatch = matchMenuChild(in: items, query: segment, allowTopAliases: false) else {
                if openedForDiscovery {
                    _ = AXUIElementPerformAction(topMatch.element, kAXCancelAction as CFString)
                }
                throw Problem("未找到菜单项「\(segment)」（路径：\(matchedTrail.joined(separator: " → "))）")
            }
            current = nextMatch.element
            matchedTrail.append(nextMatch.title)
        }

        if let enabled = attr(current, kAXEnabledAttribute) as? Bool, !enabled {
            if openedForDiscovery {
                _ = AXUIElementPerformAction(topMatch.element, kAXCancelAction as CFString)
            }
            throw Problem("菜单项「\(matchedTrail.joined(separator: " → "))」当前不可用")
        }

        try Task.checkCancellation()
        let err = AXUIElementPerformAction(current, kAXPressAction as CFString)
        guard err == .success else {
            if openedForDiscovery {
                _ = AXUIElementPerformAction(topMatch.element, kAXCancelAction as CFString)
            }
            throw Problem("触发菜单「\(matchedTrail.joined(separator: " → "))」失败（AX 错误 \(err.rawValue)）")
        }

        try await Task.sleep(nanoseconds: 80_000_000)
        return "已触发菜单：\(matchedTrail.joined(separator: " → "))"
    }

    /// Lightweight read-only Accessibility query of the focused text element's content
    /// (`kAXFocusedUIElementAttribute` -> `kAXValueAttribute` / `kAXSelectedTextAttribute`) without touching the clipboard.
    func selectAllAndReadText(in app: NSRunningApplication?) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let selfPID = ProcessInfo.processInfo.processIdentifier

        let focusedRef: CFTypeRef? = {
            if let app, !app.isTerminated, app.processIdentifier != selfPID {
                let root = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(root, 0.35)
                if let el = attr(root, kAXFocusedUIElementAttribute) { return el }
            }
            if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != selfPID {
                let root = AXUIElementCreateApplication(front.processIdentifier)
                AXUIElementSetMessagingTimeout(root, 0.35)
                if let el = attr(root, kAXFocusedUIElementAttribute) { return el }
            }
            let sys = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sys, 0.3)
            return attr(sys, kAXFocusedUIElementAttribute)
        }()

        guard let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return nil }
        let element = focusedRef as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.3)

        // Never read password / secure text fields.
        if let role = attr(element, kAXRoleAttribute) as? String, role == "AXSecureTextField" {
            return nil
        }
        if let subrole = attr(element, kAXSubroleAttribute) as? String, subrole == "AXSecureTextField" {
            return nil
        }

        let maxChars = 4000
        if let value = attr(element, kAXValueAttribute) as? String, !value.isEmpty {
            return String(value.prefix(maxChars))
        }
        if let selected = attr(element, kAXSelectedTextAttribute) as? String, !selected.isEmpty {
            return String(selected.prefix(maxChars))
        }
        if let numChars = attr(element, kAXNumberOfCharactersAttribute) as? Int, numChars > 0 {
            var range = CFRange(location: 0, length: min(numChars, maxChars))
            if let axRange = AXValueCreate(.cfRange, &range) {
                var textRef: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    element,
                    kAXStringForRangeParameterizedAttribute as CFString,
                    axRange,
                    &textRef
                ) == .success, let text = textRef as? String, !text.isEmpty {
                    return String(text.prefix(maxChars))
                }
            }
        }
        return nil
    }

    // PID-routed keys still follow the recipient's key window. Verify that it
    // matches the captured AX window before each write, shortcut and Return.
    private func keyboardDestination(_ app:NSRunningApplication?, _ id:CGWindowID?) throws -> (pid:pid_t,root:AXUIElement,window:AXUIElement) {
        try Task.checkCancellation()
        guard let app, !app.isTerminated, !app.isHidden, app.processIdentifier != getpid(),
              let id, let info=windowInfo(id,pid:app.processIdentifier) else {
            throw Problem("无法确认键盘的目标窗口，已停止输入")
        }
        let root=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.25)
        guard let ref=attr(root,kAXFocusedWindowAttribute) ?? attr(root,kAXMainWindowAttribute),
              CFGetTypeID(ref)==AXUIElementGetTypeID() else {throw Problem("目标应用没有可用的键盘窗口")}
        let window=ref as! AXUIElement
        var origin=CGPoint.zero, size=CGSize.zero
        guard let pos=attr(window,kAXPositionAttribute),let extent=attr(window,kAXSizeAttribute),
              CFGetTypeID(pos)==AXValueGetTypeID(),CFGetTypeID(extent)==AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue,.cgPoint,&origin),AXValueGetValue(extent as! AXValue,.cgSize,&size),
              abs(info.rect.minX-origin.x)<6,abs(info.rect.minY-origin.y)<6,
              abs(info.rect.width-size.width)<6,abs(info.rect.height-size.height)<6,
              PrivacyShield.shared.blockReason(app:app,windowTitle:info.title)==nil,
              PrivacyShield.shared.blockReason(app:app,windowTitle:attr(window,kAXTitleAttribute) as? String ?? "")==nil
        else {throw Problem("目标窗口已切换或受隐私保护，已停止输入")}
        return (app.processIdentifier,root,window)
    }

    private func focusedField(_ root:AXUIElement) -> AXUIElement? {
        guard let ref=attr(root,kAXFocusedUIElementAttribute),CFGetTypeID(ref)==AXUIElementGetTypeID() else {return nil}
        return (ref as! AXUIElement)
    }

    private func validField(_ field:AXUIElement, window:AXUIElement, pid:pid_t) -> Bool {
        var owner:pid_t=0
        guard AXUIElementGetPid(field,&owner) == .success,owner==pid,
              let parent=attr(field,kAXWindowAttribute),CFEqual(parent,window),
              attr(field,kAXEnabledAttribute) as? Bool != false,
              attr(field,kAXSubroleAttribute) as? String != "AXSecureTextField",
              let role=attr(field,kAXRoleAttribute) as? String else {return false}
        return ["AXTextField","AXTextArea","AXSearchField","AXComboBox"].contains(role)
    }

    func performType(
        text: String,
        at cgPoint: CGPoint?,
        app: NSRunningApplication?,
        hit: DesktopHit? = nil,
        windowID: CGWindowID? = nil,
        clearFirst: Bool,
        submit: Bool,
        stripFrame: NSRect
    ) async throws {
        let dest=try keyboardDestination(app,windowID)
        var field=hit?.node
        if field == nil, let point=cgPoint {
            var element:AXUIElement?
            AXUIElementCopyElementAtPosition(dest.root,Float(point.x),Float(point.y),&element)
            field=element
        }
        if cgPoint == nil && field == nil {field=focusedField(dest.root)}
        guard let field,validField(field,window:dest.window,pid:dest.pid) else {
            throw Problem("无法确认可编辑的普通输入框，已停止输入")
        }
        func verify(_ requireFocus:Bool) throws {
            let current=try keyboardDestination(app,windowID)
            guard CFEqual(current.window,dest.window),validField(field,window:current.window,pid:dest.pid),
                  !requireFocus || focusedField(current.root).map({CFEqual($0,field)}) == true else {
                throw Problem("输入框已变化，已停止发送按键")
            }
        }
        if let point=cgPoint,submit || !clearFirst {
            try await performClick(at:point,app:app,hit:hit,windowID:windowID,label:"输入",stripFrame:stripFrame)
        }
        try verify(submit)
        let old=attr(field,kAXValueAttribute) as? String
        let key=clearFirst ? kAXValueAttribute : kAXSelectedTextAttribute
        var writable=DarwinBoolean(false)
        let direct=AXUIElementIsAttributeSettable(field,key as CFString,&writable) == .success && writable.boolValue
        if clearFirst || !text.isEmpty {
            if direct {
                guard AXUIElementSetAttributeValue(field,key as CFString,text as CFString) == .success else {
                    throw Problem("目标应用拒绝后台输入，已停止")
                }
            } else {
                try verify(true)
                if clearFirst {
                    try await performHotkey("cmd+a",app:app,windowID:windowID)
                    try verify(true)
                    guard let old,old.isEmpty || (attr(field,kAXSelectedTextAttribute) as? String)==old else {
                        throw Problem("未确认已选中原文，已停止输入")
                    }
                    if text.isEmpty && !old.isEmpty {try await performHotkey("delete",app:app,windowID:windowID)}
                }
                // Split at Character boundaries so a surrogate pair is never separated.
                var chunk=[UniChar]()
                for char in text {
                    let units=Array(String(char).utf16)
                    if chunk.count+units.count>16 && !chunk.isEmpty {
                        try verify(true)
                        try await sendKeys(pid:dest.pid,code:0,unicode:chunk)
                        chunk.removeAll(keepingCapacity:true)
                    }
                    chunk.append(contentsOf:units)
                }
                if !chunk.isEmpty {
                    try verify(true)
                    try await sendKeys(pid:dest.pid,code:0,unicode:chunk)
                }
            }
            try await Task.sleep(nanoseconds:65_000_000)
            try verify(submit)
            guard let value=attr(field,kAXValueAttribute) as? String,
                  clearFirst ? value==text : value.contains(text) && (value != old || direct)
            else {throw Problem("未能核实输入结果，已停止后续操作")}
        }
        if submit {
            try verify(true)
            try await performHotkey("return",app:app,windowID:windowID)
        }
    }

    private func sendKeys(pid:pid_t,code:CGKeyCode,flags:CGEventFlags=[],unicode:[UniChar]=[]) async throws {
        try Task.checkCancellation()
        guard let down=CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:true),
              let up=CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:false) else {throw Problem("无法创建键盘事件")}
        for event in [down,up] {
            event.flags=flags
            event.setIntegerValueField(.eventSourceUserData,value:GlobalHotkeys.syntheticTag)
            if !unicode.isEmpty {
                unicode.withUnsafeBufferPointer {event.keyboardSetUnicodeString(stringLength:$0.count,unicodeString:$0.baseAddress!)}
            }
        }
        down.postToPid(pid)
        // Always pair a key-down, including on cancellation.
        up.postToPid(pid)
        try await Task.sleep(nanoseconds:unicode.isEmpty ? 65_000_000 : 14_000_000)
    }

    func performHotkey(_ combo: String, app:NSRunningApplication?, windowID:CGWindowID?) async throws {
        try Task.checkCancellation()
        let parts = combo.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "+")
            .map(String.init)
        guard let keyName = parts.last else { throw Problem("快捷键无效：" + combo) }

        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command", "meta", "⌘": flags.insert(.maskCommand)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "opt", "option", "alt", "⌥": flags.insert(.maskAlternate)
            case "shift", "⇧": flags.insert(.maskShift)
            default: throw Problem("不支持的修饰键：" + mod)
            }
        }

        guard let code = Self.keyCodeMap[keyName] else {
            throw Problem("不支持的按键：" + keyName)
        }
        let dest=try keyboardDestination(app,windowID)
        try await sendKeys(pid:dest.pid,code:code,flags:flags)
    }

    func performScroll(
        at cgPoint: CGPoint,
        app: NSRunningApplication?,
        windowID: CGWindowID? = nil,
        direction: String,
        amount: Int,
        stripFrame: NSRect
    ) async throws {
        try Task.checkCancellation()
        let cocoaPt = Self.cocoaPoint(fromCG: cgPoint)
        let dirLabel: String
        var dy: Int32 = 0
        var dx: Int32 = 0
        switch direction.lowercased() {
        case "up": dy = 1; dirLabel = "向上滚动"
        case "down": dy = -1; dirLabel = "向下滚动"
        case "left": dx = 1; dirLabel = "向左滚动"
        case "right": dx = -1; dirLabel = "向右滚动"
        default: dy = -1; dirLabel = "向下滚动"
        }

        try await ActionPointer.desktop.glide(from: CGPoint(x: stripFrame.midX, y: stripFrame.minY), to: cocoaPt, label: dirLabel)
        let clamped = max(1, min(12, amount))
        let ticks = max(3, min(10, clamped * 2))
        let stepLines: Int32 = 3

        // Deliver scroll directly to the target process & window at cgPoint without moving the hardware mouse.
        if let target = resolveTargetWindow(at: cgPoint, preferredApp: app, preferredWindowID: windowID) {
            for _ in 0..<ticks {
                try Task.checkCancellation()
                if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy * stepLines, wheel2: dx * stepLines, wheel3: 0) {
                    try route(ev,windowID:target.windowID,at:cgPoint)
                    ev.postToPid(target.pid)
                }
                try await Task.sleep(nanoseconds: 28_000_000)
            }
            try await Task.sleep(nanoseconds: 85_000_000)
            return
        }

        throw Problem("没有可验证的目标窗口，已停止滚动")
    }

    func performDrag(
        from startCG: CGPoint,
        to endCG: CGPoint,
        app: NSRunningApplication?,
        windowID: CGWindowID? = nil,
        label: String,
        stripFrame: NSRect
    ) async throws {
        try Task.checkCancellation()
        let startCocoa = Self.cocoaPoint(fromCG: startCG)
        let endCocoa = Self.cocoaPoint(fromCG: endCG)

        try await ActionPointer.desktop.glide(from: CGPoint(x: stripFrame.midX, y: stripFrame.minY), to: startCocoa, label: label, pressed: false)
        ActionPointer.desktop.setBadge(label: label, pressed: true)
        ScreenAnnotator.shared.showRipple(at: startCocoa)
        ScreenAnnotator.shared.updateDragTrail(from: startCocoa, to: startCocoa)
        defer {
            ActionPointer.desktop.setBadge(label: label, pressed: false)
            ScreenAnnotator.shared.clearDragTrail()
        }

        // Deliver drag directly to target process & window without ever warping the user's real cursor.
        if let target = resolveTargetWindow(at: startCG, preferredApp: app, preferredWindowID: windowID) {
            let evNum = nextEventNumber()
            if let hover = try? makeMouseEvent(type: .mouseMoved, at: startCG, button: .left, windowID: target.windowID, clickState: 0, eventNumber: evNum) {
                hover.postToPid(target.pid)
            }
            try await Task.sleep(nanoseconds: 22_000_000)

            let down = try makeMouseEvent(type: .leftMouseDown, at: startCG, button: .left, windowID: target.windowID, clickState: 1, eventNumber: evNum)
            let release=try makeMouseEvent(type:.leftMouseUp,at:startCG,button:.left,windowID:target.windowID,clickState:1,eventNumber:evNum)
            var released=false
            defer {if !released {release.postToPid(target.pid)}}
            try Task.checkCancellation()
            down.postToPid(target.pid)
            try await Task.sleep(nanoseconds: 45_000_000)

            let steps = 16
            var prevCG = startCG
            for i in 1...steps {
                try Task.checkCancellation()
                let t = CGFloat(i) / CGFloat(steps)
                let eased = t * t * (3 - 2 * t)
                let cg = CGPoint(x: startCG.x + (endCG.x - startCG.x) * eased, y: startCG.y + (endCG.y - startCG.y) * eased)
                let cocoa = Self.cocoaPoint(fromCG: cg)
                ActionPointer.desktop.moveDuringDrag(to: cocoa)
                ScreenAnnotator.shared.updateDragTrail(from: startCocoa, to: cocoa)
                let dx = Int64(round(cg.x - prevCG.x))
                let dy = Int64(round(cg.y - prevCG.y))
                if let drag = try? makeMouseEvent(type: .leftMouseDragged, at: cg, button: .left, windowID: target.windowID, clickState: 1, eventNumber: evNum, deltaX: dx, deltaY: dy) {
                    drag.postToPid(target.pid)
                }
                prevCG = cg
                try await Task.sleep(nanoseconds: 16_000_000)
            }

            let up = try makeMouseEvent(type: .leftMouseUp, at: endCG, button: .left, windowID: target.windowID, clickState: 1, eventNumber: evNum)
            up.postToPid(target.pid)
            released=true
            ActionPointer.desktop.moveDuringDrag(to: endCocoa)
            ScreenAnnotator.shared.showRipple(at: endCocoa)
            try await Task.sleep(nanoseconds: 90_000_000)
            return
        }

        throw Problem("没有可验证的目标窗口，已停止拖动")
    }

    private static let keyCodeMap: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119,
        "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111
    ]
}
