import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Scoped `AXManualAccessibility` helper and fail-closed password-field pixel masker.
///
/// Design goals:
/// 1. Enable `AXManualAccessibility = true` only for web/Electron apps during capture/AX harvest,
///    ref-counted per PID and always restored afterward.
/// 2. Fail-closed focused password-field probe with short AX messaging timeout (drilling into
///    `AXWebArea` via `kAXFocusedUIElementAttribute` and text-marker caret fallback).
/// 3. Best-effort bounded BFS scan of visible secure fields in the target window with node budget,
///    monotonic wall-clock deadline, and short TTL cache.
/// 4. Pure `CGImage` solid-black masking in pixel space before image encoding, plus pure testable
///    helpers that require no live desktop permissions.
@MainActor
final class SecureFieldMask {
    static let shared = SecureFieldMask()

    nonisolated static let manualAccessibilityAttribute = "AXManualAccessibility"
    nonisolated static let secureTextFieldRole = "AXSecureTextField"
    nonisolated static let webAreaRole = "AXWebArea"

    nonisolated static let focusedQueryTimeout: Float = 0.12
    nonisolated static let manualAXTimeout: Float = 0.15
    nonisolated static let scanQueryTimeout: Float = 0.025
    nonisolated static let defaultScanNodeBudget = 350
    nonisolated static let defaultScanDeadline: TimeInterval = 0.035
    nonisolated static let defaultScanCacheTTL: TimeInterval = 0.25
    nonisolated static let liveMaskPadding: CGFloat = 2.0

    // MARK: - Public Pure Types

    enum HoldReason: String, Equatable, Sendable {
        case accessibilityUnavailable
        case focusedSecureFieldWithoutBounds
        case focusedElementProbeFailed

        var userMessage: String {
            switch self {
            case .accessibilityUnavailable:
                return "隐私保护：辅助功能不可用，无法安全检测密码输入框，已停止截屏"
            case .focusedSecureFieldWithoutBounds:
                return "隐私保护：检测到当前焦点位于密码输入框且无法确定遮罩区域，已停止截屏"
            case .focusedElementProbeFailed:
                return "隐私保护：无法安全检测当前焦点控件状态，已停止截屏"
            }
        }
    }

    enum Verdict: Equatable, Sendable {
        case mask([CGRect])
        case hold(HoldReason)

        var maskRects: [CGRect] {
            if case .mask(let rects) = self { return rects }
            return []
        }

        var holdReason: HoldReason? {
            if case .hold(let reason) = self { return reason }
            return nil
        }
    }

    enum FocusedProbeState: Equatable, Sendable {
        case none
        case nonSecure
        case secure(bounds: CGRect?)
        case accessibilityUnavailable
        case probeFailed
    }

    /// Scoped lease for `AXManualAccessibility`. Call `restore()` (typically in `defer`) on `@MainActor`.
    final class ManualAccessibilityScope {
        private weak var owner: SecureFieldMask?
        private var pid: pid_t?

        fileprivate init(owner: SecureFieldMask?, pid: pid_t?) {
            self.owner = owner
            self.pid = pid
        }

        @MainActor
        func restore() {
            guard let activePID = pid else { return }
            let targetOwner = owner
            pid = nil
            owner = nil
            targetOwner?.releaseManualAccessibility(for: activePID)
        }

        deinit {
            guard let activePID = pid, let targetOwner = owner else { return }
            Task { @MainActor in
                targetOwner.releaseManualAccessibility(for: activePID)
            }
        }
    }

    // MARK: - Internal State

    private struct ManualAXLease {
        var refCount: Int
        var didEnable: Bool
        var alreadyEnabled: Bool
    }

    private struct ScanCacheKey: Hashable {
        let pid: pid_t
        let windowID: CGWindowID
        let originXBits: UInt64
        let originYBits: UInt64
        let widthBits: UInt64
        let heightBits: UInt64

        init(pid: pid_t, windowID: CGWindowID, bounds: CGRect) {
            self.pid = pid
            self.windowID = windowID
            self.originXBits = Self.quantizedBits(bounds.origin.x)
            self.originYBits = Self.quantizedBits(bounds.origin.y)
            self.widthBits = Self.quantizedBits(bounds.size.width)
            self.heightBits = Self.quantizedBits(bounds.size.height)
        }

        private static func quantizedBits(_ value: CGFloat) -> UInt64 {
            let d = Double(value)
            guard d.isFinite else { return d.bitPattern }
            let rounded = d.rounded()
            return (rounded == 0 ? 0.0 : rounded).bitPattern
        }
    }

    private struct ScanCacheEntry {
        let rects: [CGRect]
        let expiresAt: Double
    }

    private var manualAXLeases: [pid_t: ManualAXLease] = [:]
    private var scanCache: [ScanCacheKey: ScanCacheEntry] = [:]

    init() {}

    func clearCache() {
        scanCache.removeAll()
    }

    func invalidateCache(for pid: pid_t? = nil) {
        guard let pid else {
            scanCache.removeAll()
            return
        }
        scanCache = scanCache.filter { $0.key.pid != pid }
    }

    // MARK: - (a) Scoped AXManualAccessibility Helper

    static func shouldEnableManualAccessibility(for app: NSRunningApplication?) -> Bool {
        DesktopEngine.isWebOrElectronApp(app)
    }

    /// Enables `AXManualAccessibility = true` on Chromium/Electron/web apps for the lifetime
    /// of the returned scope. Native apps return a no-op scope with zero AX IPC overhead.
    func acquireManualAccessibility(for app: NSRunningApplication?) -> ManualAccessibilityScope {
        guard let app,
              !app.isTerminated,
              AXIsProcessTrusted(),
              Self.shouldEnableManualAccessibility(for: app) else {
            return ManualAccessibilityScope(owner: nil, pid: nil)
        }

        let pid = app.processIdentifier
        if var existing = manualAXLeases[pid] {
            existing.refCount += 1
            if !existing.didEnable && !existing.alreadyEnabled {
                let appElement = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appElement, Self.manualAXTimeout)
                var currentRef: CFTypeRef?
                let readErr = AXUIElementCopyAttributeValue(
                    appElement,
                    Self.manualAccessibilityAttribute as CFString,
                    &currentRef
                )
                if readErr == .success, (currentRef as? Bool) == true {
                    existing.alreadyEnabled = true
                } else {
                    let setErr = AXUIElementSetAttributeValue(
                        appElement,
                        Self.manualAccessibilityAttribute as CFString,
                        kCFBooleanTrue
                    )
                    existing.didEnable = (setErr == .success)
                }
            }
            manualAXLeases[pid] = existing
            return ManualAccessibilityScope(owner: self, pid: pid)
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, Self.manualAXTimeout)

        var currentRef: CFTypeRef?
        let readErr = AXUIElementCopyAttributeValue(
            appElement,
            Self.manualAccessibilityAttribute as CFString,
            &currentRef
        )
        let alreadyEnabled = (readErr == .success) && ((currentRef as? Bool) == true)

        var didEnable = false
        if !alreadyEnabled {
            let setErr = AXUIElementSetAttributeValue(
                appElement,
                Self.manualAccessibilityAttribute as CFString,
                kCFBooleanTrue
            )
            didEnable = (setErr == .success)
        }

        manualAXLeases[pid] = ManualAXLease(refCount: 1, didEnable: didEnable, alreadyEnabled: alreadyEnabled)
        return ManualAccessibilityScope(owner: self, pid: pid)
    }

    fileprivate func releaseManualAccessibility(for pid: pid_t) {
        guard var lease = manualAXLeases[pid] else { return }
        lease.refCount -= 1
        if lease.refCount > 0 {
            manualAXLeases[pid] = lease
            return
        }
        manualAXLeases.removeValue(forKey: pid)
        guard lease.didEnable else { return }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, Self.manualAXTimeout)
        _ = AXUIElementSetAttributeValue(
            appElement,
            Self.manualAccessibilityAttribute as CFString,
            kCFBooleanFalse
        )
    }

    func withManualAccessibility<T>(
        for app: NSRunningApplication?,
        body: () async throws -> T
    ) async rethrows -> T {
        let scope = acquireManualAccessibility(for: app)
        defer { scope.restore() }
        return try await body()
    }

    // MARK: - (b) & (c) Live Verdict (Fail-Closed Focus + Bounded Window Scan)

    func verdict(
        for app: NSRunningApplication?,
        window: AXUIElement?,
        windowID: CGWindowID?,
        captureBounds: CGRect,
        isFullScreen: Bool,
        additionalWindows: [(pid: pid_t, windowID: CGWindowID, frame: CGRect)] = []
    ) -> Verdict {
        guard AXIsProcessTrusted() else {
            return .hold(.accessibilityUnavailable)
        }
        guard Self.isValidRect(captureBounds) else {
            return .hold(.focusedElementProbeFailed)
        }

        let focusedState = probeFocusedElement(
            app: app,
            targetWindow: window,
            isFullScreen: isFullScreen
        )

        var requireFocusedInsideCaptureBounds = true
        if case .secure(let bounds) = focusedState,
           isFullScreen,
           let bounds,
           Self.isValidRect(bounds),
           Self.isContainedOnAnotherDisplay(bounds, excluding: captureBounds) {
            requireFocusedInsideCaptureBounds = false
        }

        // Fast fail-closed exit before spending any budget scanning the window tree.
        let focusOnly = Self.evaluate(
            focused: focusedState,
            scannedRects: [],
            captureBounds: captureBounds,
            padding: Self.liveMaskPadding,
            requireFocusedInsideCaptureBounds: requireFocusedInsideCaptureBounds
        )
        if case .hold = focusOnly {
            return focusOnly
        }

        var scannedRects: [CGRect] = []
        if let window, let pid = app?.processIdentifier {
            scannedRects.append(contentsOf: scanVisibleSecureFields(
                in: window,
                pid: pid,
                windowID: windowID,
                captureBounds: captureBounds
            ))
        }

        if isFullScreen && !additionalWindows.isEmpty {
            let extra = scanAdditionalVisibleWindows(
                additionalWindows,
                excludingPID: window != nil ? app?.processIdentifier : nil,
                excludingWindow: window,
                captureBounds: captureBounds
            )
            scannedRects.append(contentsOf: extra)
        }

        return Self.evaluate(
            focused: focusedState,
            scannedRects: scannedRects,
            captureBounds: captureBounds,
            padding: Self.liveMaskPadding,
            requireFocusedInsideCaptureBounds: requireFocusedInsideCaptureBounds
        )
    }

    private func scanAdditionalVisibleWindows(
        _ windows: [(pid: pid_t, windowID: CGWindowID, frame: CGRect)],
        excludingPID: pid_t?,
        excludingWindow: AXUIElement?,
        captureBounds: CGRect
    ) -> [CGRect] {
        let totalDeadline = now() + 0.08
        var results: [CGRect] = []
        var scannedCount = 0
        var windowsByPID: [pid_t: [AXUIElement]] = [:]

        for item in windows where scannedCount < 8 && now() < totalDeadline {
            guard Self.isValidRect(item.frame), item.frame.intersects(captureBounds) else { continue }
            let axWindows: [AXUIElement]
            if let cached = windowsByPID[item.pid] {
                axWindows = cached
            } else {
                let root = AXUIElementCreateApplication(item.pid)
                AXUIElementSetMessagingTimeout(root, Self.scanQueryTimeout)
                var ref: CFTypeRef?
                let fetched: [AXUIElement]
                if AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &ref) == .success,
                   let list = ref as? [AXUIElement] {
                    fetched = list
                } else {
                    fetched = []
                }
                windowsByPID[item.pid] = fetched
                axWindows = fetched
            }

            guard let matched = axWindows.first(where: { candidate in
                if let excludingWindow, item.pid == excludingPID, CFEqual(candidate, excludingWindow) {
                    return false
                }
                guard let frame = Self.axFrame(of: candidate) else { return false }
                return abs(frame.minX - item.frame.minX) < 8 &&
                       abs(frame.minY - item.frame.minY) < 8 &&
                       abs(frame.width - item.frame.width) < 8 &&
                       abs(frame.height - item.frame.height) < 8
            }) else {
                continue
            }

            let remainingTime = totalDeadline - now()
            guard remainingTime > 0.002 else { break }
            scannedCount += 1
            let perWindowDeadline = min(Self.defaultScanDeadline, remainingTime)
            let clippedWindowBounds = item.frame.intersection(captureBounds)
            guard Self.isValidRect(clippedWindowBounds) else { continue }
            results.append(contentsOf: scanVisibleSecureFields(
                in: matched,
                pid: item.pid,
                windowID: item.windowID,
                captureBounds: clippedWindowBounds,
                nodeBudget: 180,
                deadline: perWindowDeadline,
                cacheTTL: Self.defaultScanCacheTTL
            ))
        }

        return results
    }

    private func probeFocusedElement(
        app: NSRunningApplication?,
        targetWindow: AXUIElement?,
        isFullScreen: Bool
    ) -> FocusedProbeState {
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let targetPID = app?.processIdentifier
        let appIsFrontmost = (targetPID != nil && targetPID == frontmostPID)

        var focusedElement: AXUIElement?

        if isFullScreen {
            let sysWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sysWide, Self.focusedQueryTimeout)
            switch copyElementAttribute(sysWide, kAXFocusedUIElementAttribute) {
            case .element(let el):
                focusedElement = el
            case .apiDisabled:
                return .accessibilityUnavailable
            case .timedOut, .failed:
                return .probeFailed
            case .absent:
                break
            }
        }

        if focusedElement == nil, let pid = targetPID {
            let appRoot = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appRoot, Self.focusedQueryTimeout)
            switch copyElementAttribute(appRoot, kAXFocusedUIElementAttribute) {
            case .element(let el):
                focusedElement = el
            case .apiDisabled:
                return .accessibilityUnavailable
            case .timedOut, .failed:
                return .probeFailed
            case .absent:
                break
            }
        }

        if focusedElement == nil, appIsFrontmost, !isFullScreen, let pid = targetPID {
            let sysWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sysWide, Self.focusedQueryTimeout)
            switch copyElementAttribute(sysWide, kAXFocusedUIElementAttribute) {
            case .element(let el):
                var owner: pid_t = 0
                if AXUIElementGetPid(el, &owner) == .success, owner == pid {
                    focusedElement = el
                }
            case .apiDisabled:
                return .accessibilityUnavailable
            case .timedOut, .failed:
                return .probeFailed
            case .absent:
                break
            }
        }

        guard let rawFocused = focusedElement else {
            return .none
        }

        // For single-window capture, ignore a focused element proved to belong to another window.
        if !isFullScreen, let targetWindow {
            AXUIElementSetMessagingTimeout(rawFocused, Self.focusedQueryTimeout)
            switch copyElementAttribute(rawFocused, kAXWindowAttribute) {
            case .element(let ownerWindow) where !CFEqual(ownerWindow, targetWindow):
                return .none
            case .apiDisabled:
                return .accessibilityUnavailable
            case .timedOut, .failed:
                return .probeFailed
            case .element, .absent:
                break
            }
        }

        return inspectFocusedElement(rawFocused)
    }

    private func inspectFocusedElement(_ initial: AXUIElement) -> FocusedProbeState {
        var current = initial
        for _ in 0..<4 {
            AXUIElementSetMessagingTimeout(current, Self.focusedQueryTimeout)
            let roleResult = copyStringAttribute(current, kAXRoleAttribute)
            switch roleResult {
            case .apiDisabled:
                return .accessibilityUnavailable
            case .timedOut, .failed, .absent:
                return .probeFailed
            case .value(let role):
                let subroleResult = copyStringAttribute(current, kAXSubroleAttribute)
                switch subroleResult {
                case .apiDisabled:
                    return .accessibilityUnavailable
                case .timedOut, .failed:
                    return .probeFailed
                case .value(let subrole):
                    if Self.isSecureField(role: role, subrole: subrole) {
                        return .secure(bounds: Self.axFrame(of: current))
                    }
                case .absent:
                    if Self.isSecureField(role: role, subrole: nil) {
                        return .secure(bounds: Self.axFrame(of: current))
                    }
                }

                if role == Self.webAreaRole {
                    switch drillIntoWebArea(current) {
                    case .element(let deeper):
                        current = deeper
                        continue
                    case .apiDisabled:
                        return .accessibilityUnavailable
                    case .timedOut, .failed:
                        return .probeFailed
                    case .absent:
                        return .nonSecure
                    }
                }

                // If caret landed on static text inside a secure field (common in WebKit/Chromium text markers),
                // inspect its immediate parent to ensure password fields are never missed.
                if role == kAXStaticTextRole as String {
                    switch copyElementAttribute(current, kAXParentAttribute) {
                    case .apiDisabled:
                        return .accessibilityUnavailable
                    case .timedOut, .failed:
                        return .probeFailed
                    case .absent:
                        break
                    case .element(let parent):
                        AXUIElementSetMessagingTimeout(parent, Self.focusedQueryTimeout)
                        let pRole: String?
                        switch copyStringAttribute(parent, kAXRoleAttribute) {
                        case .apiDisabled:
                            return .accessibilityUnavailable
                        case .timedOut, .failed:
                            return .probeFailed
                        case .value(let value):
                            pRole = value
                        case .absent:
                            pRole = nil
                        }
                        let pSubrole: String?
                        switch copyStringAttribute(parent, kAXSubroleAttribute) {
                        case .apiDisabled:
                            return .accessibilityUnavailable
                        case .timedOut, .failed:
                            return .probeFailed
                        case .value(let value):
                            pSubrole = value
                        case .absent:
                            pSubrole = nil
                        }
                        if Self.isSecureField(role: pRole, subrole: pSubrole) {
                            return .secure(bounds: Self.axFrame(of: parent) ?? Self.axFrame(of: current))
                        }
                    }
                }

                return .nonSecure
            }
        }
        return .probeFailed
    }

    private func drillIntoWebArea(_ webArea: AXUIElement) -> ElementLookup {
        switch copyElementAttribute(webArea, kAXFocusedUIElementAttribute) {
        case .element(let focusedChild):
            if !CFEqual(focusedChild, webArea) {
                return .element(focusedChild)
            }
        case .apiDisabled:
            return .apiDisabled
        case .timedOut:
            return .timedOut
        case .failed:
            return .failed
        case .absent:
            break
        }

        // Caret fallback via AXSelectedTextMarkerRange -> AXStartTextMarkerForTextMarkerRange -> AXUIElementForTextMarker
        let rangeRef: CFTypeRef
        switch copyRawAttribute(webArea, "AXSelectedTextMarkerRange") {
        case .value(let ref):
            rangeRef = ref
        case .apiDisabled:
            return .apiDisabled
        case .timedOut:
            return .timedOut
        case .failed:
            return .failed
        case .absent:
            return .absent
        }

        let startMarkerRef: CFTypeRef
        switch copyParameterizedAttribute(webArea, "AXStartTextMarkerForTextMarkerRange", parameter: rangeRef) {
        case .value(let ref):
            startMarkerRef = ref
        case .apiDisabled:
            return .apiDisabled
        case .timedOut:
            return .timedOut
        case .failed:
            return .failed
        case .absent:
            return .absent
        }

        switch copyParameterizedAttribute(webArea, "AXUIElementForTextMarker", parameter: startMarkerRef) {
        case .value(let caretElementRef):
            guard CFGetTypeID(caretElementRef) == AXUIElementGetTypeID() else {
                return .absent
            }
            let caretElement = caretElementRef as! AXUIElement
            return CFEqual(caretElement, webArea) ? .absent : .element(caretElement)
        case .apiDisabled:
            return .apiDisabled
        case .timedOut:
            return .timedOut
        case .failed:
            return .failed
        case .absent:
            return .absent
        }
    }

    private func scanVisibleSecureFields(
        in window: AXUIElement,
        pid: pid_t,
        windowID: CGWindowID?,
        captureBounds: CGRect,
        nodeBudget: Int = defaultScanNodeBudget,
        deadline: TimeInterval = defaultScanDeadline,
        cacheTTL: TimeInterval = defaultScanCacheTTL
    ) -> [CGRect] {
        guard Self.isValidRect(captureBounds) else { return [] }

        let timestamp = now()
        var cacheKey: ScanCacheKey?
        if let windowID, cacheTTL > 0 {
            let key = ScanCacheKey(pid: pid, windowID: windowID, bounds: captureBounds)
            cacheKey = key
            if let cached = scanCache[key], timestamp < cached.expiresAt {
                return cached.rects
            }
        }

        let stopAt = timestamp + deadline
        AXUIElementSetMessagingTimeout(window, Self.scanQueryTimeout)

        var queue: [AXUIElement] = [window]
        var head = 0
        var visited = 0
        var found: [CGRect] = []
        var completedFullScan = true

        while head < queue.count, visited < nodeBudget, now() < stopAt {
            let node = queue[head]
            head += 1
            visited += 1

            AXUIElementSetMessagingTimeout(node, Self.scanQueryTimeout)

            if let hidden = copyBoolAttribute(node, kAXHiddenAttribute), hidden {
                continue
            }

            let roleLookup = copyStringAttribute(node, kAXRoleAttribute, timeout: Self.scanQueryTimeout)
            switch roleLookup {
            case .timedOut, .failed, .apiDisabled:
                completedFullScan = false
            case .value, .absent:
                break
            }
            let role = roleLookup.stringValue
            if role == kAXMenuBarRole as String || role == kAXMenuRole as String || role == kAXScrollBarRole as String {
                continue
            }

            let subrole: String?
            if role == kAXTextFieldRole as String ||
               role == Self.secureTextFieldRole ||
               role == kAXTextAreaRole as String ||
               role == "AXSearchField" ||
               role == kAXComboBoxRole as String {
                let subroleLookup = copyStringAttribute(node, kAXSubroleAttribute, timeout: Self.scanQueryTimeout)
                if case .timedOut = subroleLookup { completedFullScan = false }
                if case .failed = subroleLookup { completedFullScan = false }
                subrole = subroleLookup.stringValue
            } else {
                subrole = nil
            }

            if Self.isSecureField(role: role, subrole: subrole) {
                if let frame = Self.axFrame(of: node), frame.intersects(captureBounds) {
                    found.append(frame)
                }
                continue
            }

            let remaining = nodeBudget - queue.count
            guard remaining > 0 else {
                completedFullScan = false
                continue
            }

            let (children, childrenComplete) = copyChildren(of: node)
            if !childrenComplete {
                completedFullScan = false
            }
            if !children.isEmpty {
                if children.count > remaining {
                    completedFullScan = false
                }
                let limit = min(children.count, remaining)
                queue.append(contentsOf: children[0..<limit])
            }
        }

        if head < queue.count {
            completedFullScan = false
        }

        if completedFullScan, let cacheKey, cacheTTL > 0 {
            if scanCache.count >= 32 {
                scanCache = scanCache.filter { $0.value.expiresAt > timestamp }
            }
            scanCache[cacheKey] = ScanCacheEntry(rects: found, expiresAt: now() + cacheTTL)
        }

        return found
    }

    // MARK: - (d) & (e) Pure Testable Helpers (No Live Permissions Required)

    nonisolated static func isSecureField(role: String?, subrole: String?) -> Bool {
        role == secureTextFieldRole || subrole == secureTextFieldRole
    }

    nonisolated static func isValidRect(_ rect: CGRect) -> Bool {
        !rect.isNull &&
        !rect.isInfinite &&
        rect.origin.x.isFinite &&
        rect.origin.y.isFinite &&
        rect.size.width.isFinite &&
        rect.size.height.isFinite &&
        rect.maxX.isFinite &&
        rect.maxY.isFinite &&
        rect.size.width >= 2 &&
        rect.size.height >= 2
    }

    private nonisolated static func isFiniteNonEmptyRect(_ rect: CGRect) -> Bool {
        !rect.isNull &&
        !rect.isInfinite &&
        rect.origin.x.isFinite &&
        rect.origin.y.isFinite &&
        rect.size.width.isFinite &&
        rect.size.height.isFinite &&
        rect.maxX.isFinite &&
        rect.maxY.isFinite &&
        rect.size.width > 0 &&
        rect.size.height > 0
    }

    /// Expands `rect` by `padding` on all sides and clips to `captureBounds`.
    /// Returns `nil` if `rect` or `captureBounds` is invalid or they do not intersect.
    nonisolated static func clipRect(
        _ rect: CGRect,
        to captureBounds: CGRect,
        padding: CGFloat = 0
    ) -> CGRect? {
        guard isFiniteNonEmptyRect(rect), isValidRect(captureBounds) else { return nil }
        let safePadding = max(0, padding)
        let expanded = safePadding > 0 ? rect.insetBy(dx: -safePadding, dy: -safePadding) : rect
        let clipped = expanded.intersection(captureBounds)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width >= 1, clipped.height >= 1 else {
            return nil
        }
        return clipped
    }

    private nonisolated static func deduplicateRects(_ rects: [CGRect]) -> [CGRect] {
        guard rects.count > 1 else { return rects }
        var result: [CGRect] = []
        result.reserveCapacity(rects.count)
        for (i, candidate) in rects.enumerated() {
            var redundant = false
            for (j, other) in rects.enumerated() where i != j {
                if other.equalTo(candidate) {
                    if j < i {
                        redundant = true
                        break
                    }
                } else if other.contains(candidate) {
                    redundant = true
                    break
                }
            }
            if !redundant {
                result.append(candidate)
            }
        }
        return result
    }

    /// Filters, clips, and removes duplicate/contained Quartz rects within `captureBounds`.
    nonisolated static func normalizeRects(
        _ rects: [CGRect],
        within captureBounds: CGRect,
        padding: CGFloat = 0
    ) -> [CGRect] {
        var clipped: [CGRect] = []
        clipped.reserveCapacity(rects.count)
        for rect in rects {
            if let valid = clipRect(rect, to: captureBounds, padding: padding) {
                clipped.append(valid)
            }
        }
        return deduplicateRects(clipped)
    }

    /// Pure fail-closed verdict combiner for unit testing and live evaluation.
    nonisolated static func evaluate(
        focused: FocusedProbeState,
        scannedRects: [CGRect] = [],
        captureBounds: CGRect,
        padding: CGFloat = 0,
        requireFocusedInsideCaptureBounds: Bool = true
    ) -> Verdict {
        switch focused {
        case .accessibilityUnavailable:
            return .hold(.accessibilityUnavailable)
        case .probeFailed:
            return .hold(.focusedElementProbeFailed)
        case .secure(let bounds):
            guard let bounds, isValidRect(bounds) else {
                return .hold(.focusedSecureFieldWithoutBounds)
            }
            let clippedFocus = clipRect(bounds, to: captureBounds, padding: padding)
            if clippedFocus == nil && requireFocusedInsideCaptureBounds {
                return .hold(.focusedSecureFieldWithoutBounds)
            }
            var normalized = normalizeRects(scannedRects, within: captureBounds, padding: padding)
            if let clippedFocus {
                normalized = deduplicateRects([clippedFocus] + normalized)
            }
            return .mask(normalized)
        case .none, .nonSecure:
            return .mask(normalizeRects(scannedRects, within: captureBounds, padding: padding))
        }
    }

    /// Converts a Quartz global rect (top-left origin, Y-down) inside `captureBounds` into
    /// integer-aligned image pixel coordinates (top-left origin, row 0 = top of `CGImage`).
    nonisolated static func imagePixelRect(
        for quartzRect: CGRect,
        in captureBounds: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGRect? {
        guard imageWidth > 0, imageHeight > 0,
              let clipped = clipRect(quartzRect, to: captureBounds, padding: 0) else {
            return nil
        }

        let scaleX = CGFloat(imageWidth) / captureBounds.width
        let scaleY = CGFloat(imageHeight) / captureBounds.height

        let minX = max(0, min(CGFloat(imageWidth), floor((clipped.minX - captureBounds.minX) * scaleX)))
        let maxX = max(0, min(CGFloat(imageWidth), ceil((clipped.maxX - captureBounds.minX) * scaleX)))
        let minY = max(0, min(CGFloat(imageHeight), floor((clipped.minY - captureBounds.minY) * scaleY)))
        let maxY = max(0, min(CGFloat(imageHeight), ceil((clipped.maxY - captureBounds.minY) * scaleY)))

        let width = maxX - minX
        let height = maxY - minY
        guard width >= 1, height >= 1 else { return nil }
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    /// Converts a Quartz global rect into CoreGraphics `CGContext` coordinates (bottom-left origin, Y-up).
    nonisolated static func cgContextRect(
        for quartzRect: CGRect,
        in captureBounds: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGRect? {
        guard let topLeft = imagePixelRect(
            for: quartzRect,
            in: captureBounds,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        ) else {
            return nil
        }
        return CGRect(
            x: topLeft.minX,
            y: CGFloat(imageHeight) - topLeft.maxY,
            width: topLeft.width,
            height: topLeft.height
        )
    }

    /// Pure `CGImage` masker: fills all secure-field rects (Quartz global coordinates) with solid
    /// opaque black before image encoding. Returns the original image unchanged if no valid rects
    /// intersect `captureBounds`, or `nil` if rendering a required mask fails (fail-closed).
    nonisolated static func maskImage(
        _ image: CGImage,
        quartzRects: [CGRect],
        captureBounds: CGRect
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        if !quartzRects.isEmpty && !isValidRect(captureBounds) {
            return nil
        }

        let contextRects = quartzRects.compactMap {
            cgContextRect(for: $0, in: captureBounds, imageWidth: width, imageHeight: height)
        }
        guard !contextRects.isEmpty else {
            return image
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.interpolationQuality = .none
        context.draw(image, in: fullRect)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in contextRects {
            context.fill(rect)
        }
        return context.makeImage()
    }

    /// Reads an RGBA pixel at top-left pixel coordinates `(x, y)` (row 0 = top edge of `image`).
    /// Intended for deterministic unit testing of pixel masking without live desktop permissions.
    nonisolated static func samplePixel(
        in image: CGImage,
        x: Int,
        y: Int
    ) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        guard x >= 0, y >= 0, x < image.width, y < image.height else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        // Shift so top-left pixel (x, y) lands at the 1x1 context's (0, 0).
        let cgY = image.height - 1 - y
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: -x, y: -cgY, width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    // MARK: - Low-Level AX Helpers

    private enum RawLookup {
        case value(CFTypeRef)
        case absent
        case apiDisabled
        case timedOut
        case failed
    }

    private enum ElementLookup {
        case element(AXUIElement)
        case absent
        case apiDisabled
        case timedOut
        case failed
    }

    private enum StringLookup {
        case value(String)
        case absent
        case apiDisabled
        case timedOut
        case failed

        var stringValue: String? {
            if case .value(let s) = self { return s }
            return nil
        }
    }

    private func copyRawAttribute(_ element: AXUIElement, _ attribute: String) -> RawLookup {
        let start = now()
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        let elapsed = now() - start
        switch err {
        case .success:
            guard let ref else { return .absent }
            return .value(ref)
        case .noValue, .attributeUnsupported, .notImplemented:
            return .absent
        case .apiDisabled:
            return .apiDisabled
        case .cannotComplete:
            return elapsed >= Double(Self.focusedQueryTimeout) * 0.8 ? .timedOut : .failed
        default:
            return .failed
        }
    }

    private func copyParameterizedAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        parameter: CFTypeRef
    ) -> RawLookup {
        let start = now()
        var ref: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(element, attribute as CFString, parameter, &ref)
        let elapsed = now() - start
        switch err {
        case .success:
            guard let ref else { return .absent }
            return .value(ref)
        case .noValue, .attributeUnsupported, .notImplemented, .parameterizedAttributeUnsupported:
            return .absent
        case .apiDisabled:
            return .apiDisabled
        case .cannotComplete:
            return elapsed >= Double(Self.focusedQueryTimeout) * 0.8 ? .timedOut : .failed
        default:
            return .failed
        }
    }

    private func copyElementAttribute(_ element: AXUIElement, _ attribute: String) -> ElementLookup {
        let start = now()
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        let elapsed = now() - start
        switch err {
        case .success:
            guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return .absent }
            return .element(ref as! AXUIElement)
        case .noValue, .attributeUnsupported, .notImplemented:
            return .absent
        case .apiDisabled:
            return .apiDisabled
        case .cannotComplete:
            return elapsed >= Double(Self.focusedQueryTimeout) * 0.8 ? .timedOut : .failed
        default:
            return .failed
        }
    }

    private func copyStringAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        timeout: Float = focusedQueryTimeout
    ) -> StringLookup {
        let start = now()
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        let elapsed = now() - start
        switch err {
        case .success:
            if let s = ref as? String { return .value(s) }
            return .absent
        case .noValue, .attributeUnsupported, .notImplemented:
            return .absent
        case .apiDisabled:
            return .apiDisabled
        case .cannotComplete:
            return elapsed >= Double(timeout) * 0.8 ? .timedOut : .failed
        default:
            return .failed
        }
    }

    private func copyBoolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? Bool
    }

    private func copyChildren(of element: AXUIElement) -> (children: [AXUIElement], complete: Bool) {
        var ref: CFTypeRef?
        let visErr = AXUIElementCopyAttributeValue(element, kAXVisibleChildrenAttribute as CFString, &ref)
        if visErr == .success, let visible = ref as? [AXUIElement], !visible.isEmpty {
            return (visible, true)
        }
        ref = nil
        let allErr = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref)
        if allErr == .success, let all = ref as? [AXUIElement] {
            return (all, true)
        }
        let benign = allErr == .noValue || allErr == .attributeUnsupported || allErr == .notImplemented
        return ([], benign)
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
           AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let posRef, let sizeRef,
           CFGetTypeID(posRef) == AXValueGetTypeID(),
           CFGetTypeID(sizeRef) == AXValueGetTypeID() {
            var origin = CGPoint.zero
            var size = CGSize.zero
            if AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
               AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) {
                let rect = CGRect(origin: origin, size: size)
                if isValidRect(rect) {
                    return rect
                }
            }
        }

        // Fallback to AXFrame (used by some Chromium/Electron/WebKit accessibility nodes).
        var frameRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXFrame" as CFString, &frameRef) == .success,
           let frameRef,
           CFGetTypeID(frameRef) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(frameRef as! AXValue, .cgRect, &rect), isValidRect(rect) {
                return rect
            }
        }

        return nil
    }

    private static func isContainedOnAnotherDisplay(_ rect: CGRect, excluding captureBounds: CGRect) -> Bool {
        guard !captureBounds.intersects(rect) else { return false }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        for screen in NSScreen.screens {
            let cgFrame = DesktopEngine.cgRect(fromCocoa: screen.frame)
            if !cgFrame.equalTo(captureBounds), cgFrame.contains(center) {
                return true
            }
        }
        return false
    }
}
