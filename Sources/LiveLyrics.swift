import AppKit
import SwiftUI
import ScreenCaptureKit

enum CaptionTone: Equatable, Sendable {
    case normal
    case prompt
    case alert
}

struct CaptionQuickAction: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let command: String
    let isPrimary: Bool

    init(id: String = UUID().uuidString, title: String, command: String, isPrimary: Bool = false) {
        self.id = id
        self.title = title
        self.command = command
        self.isPrimary = isPrimary
    }
}

enum CaptionMarkdown {
    enum Block: Equatable, Sendable {
        case prose(String)
        case code(language: String?, body: String)
    }

    static func parse(_ input: String) -> [Block] {
        guard !input.isEmpty else { return [] }
        var lines: [String] = []
        var line = ""
        var previousWasCR = false
        for scalar in input.unicodeScalars {
            if scalar == "\r" || scalar == "\n" {
                if scalar != "\n" || !previousWasCR {
                    lines.append(line)
                    line = ""
                }
            } else {
                line.unicodeScalars.append(scalar)
            }
            previousWasCR = scalar == "\r"
        }
        lines.append(line)

        var blocks: [Block] = []
        var proseLines: [String] = []
        var codeLines: [String] = []
        var inCode = false
        var fenceLength = 0
        var currentLanguage: String?

        func flushProse() {
            var start = 0
            var end = proseLines.count
            while start < end, proseLines[start].trimmingCharacters(in: .whitespaces).isEmpty {
                start += 1
            }
            while end > start, proseLines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                end -= 1
            }
            if start < end {
                blocks.append(.prose(proseLines[start..<end].joined(separator: "\n")))
            }
            proseLines.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if !inCode {
                if let fence = parseOpeningFence(line) {
                    flushProse()
                    inCode = true
                    fenceLength = fence.length
                    currentLanguage = fence.language
                    codeLines.removeAll(keepingCapacity: true)
                } else {
                    proseLines.append(line)
                }
            } else if isClosingFence(line, minLength: fenceLength) {
                blocks.append(.code(language: currentLanguage, body: codeLines.joined(separator: "\n")))
                codeLines.removeAll(keepingCapacity: true)
                inCode = false
                fenceLength = 0
                currentLanguage = nil
            } else {
                codeLines.append(line)
            }
        }

        if inCode {
            blocks.append(.code(language: currentLanguage, body: codeLines.joined(separator: "\n")))
        } else {
            flushProse()
        }

        return blocks
    }

    private static func parseOpeningFence(_ line: String) -> (length: Int, language: String?)? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard trimmed.hasPrefix("```") else { return nil }
        let backticks = trimmed.prefix(while: { $0 == "`" })
        let rest = trimmed.dropFirst(backticks.count)
        if rest.contains("`") { return nil }
        let info = rest.trimmingCharacters(in: .whitespaces)
        return (backticks.count, info.isEmpty ? nil : info)
    }

    private static func isClosingFence(_ line: String, minLength: Int) -> Bool {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard trimmed.hasPrefix("```") else { return false }
        let backticks = trimmed.prefix(while: { $0 == "`" })
        guard backticks.count >= minLength else { return false }
        return trimmed.dropFirst(backticks.count).trimmingCharacters(in: .whitespaces).isEmpty
    }
}

// Sum local contrast so fine text, icons and borders carry more cost than flat areas.
// The small grayscale buffer is used locally for this one placement only.
struct CaptionDetail {
    private let sums: [Int]
    private let bounds: CGRect
    private let w: Int, h: Int
    init?(_ image: CGImage, screen: CGRect) {
        let width = image.width, height = image.height
        guard width > 1, height > 1,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue
              ),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var table = [Int](repeating: 0, count: (width + 1) * (height + 1))
        for y in 0..<height {
            var row = 0
            for x in 0..<width {
                let i = y * width + x
                let v = Int(pixels[i])
                let dx = x == 0 ? 0 : abs(v - Int(pixels[i - 1]))
                let dy = y == 0 ? 0 : abs(v - Int(pixels[i - width]))
                row += min(55, max(0, dx + dy - 3))
                table[(y + 1) * (width + 1) + x + 1] = row + table[y * (width + 1) + x + 1]
            }
        }
        bounds = screen
        w = width
        h = height
        sums = table
    }

    func density(_ r: CGRect) -> CGFloat {
        func x(_ px: CGFloat) -> Int { min(w, max(0, Int((px - bounds.minX) * CGFloat(w) / bounds.width))) }
        func y(_ py: CGFloat) -> Int { min(h, max(0, Int((bounds.maxY - py) * CGFloat(h) / bounds.height))) }
        let a = x(r.minX), b = x(r.maxX), c = y(r.maxY), d = y(r.minY)
        let total = sums[d * (w + 1) + b] - sums[d * (w + 1) + a] - sums[c * (w + 1) + b] + sums[c * (w + 1) + a]
        return CGFloat(total) / CGFloat(max(1, (b - a) * (d - c)))
    }
}

private final class CaptionHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class CaptionAppearance: ObservableObject {
    @Published var entered: Bool

    init(entered: Bool = true) {
        self.entered = entered
    }
}

final class CaptionHover: ObservableObject {
    @Published var inside = false {
        didSet {
            if !inside {
                activeControls.removeAll()
            }
        }
    }
    private var activeControls: Set<String> = []

    var isOverControl: Bool { !activeControls.isEmpty }

    func setControl(_ id: String, hovered: Bool) {
        if hovered {
            activeControls.insert(id)
        } else {
            activeControls.remove(id)
        }
    }

    func reset() {
        inside = false
        activeControls.removeAll()
    }
}

@MainActor
final class LiveLyrics: NSPanel {
    private var monitor: Task<Void, Never>?
    var onDismiss: ((Int) -> Void)?
    var onQuickAction: ((String) -> Void)?
    private var dismissed: Int?
    private let hover = CaptionHover()
    private let entrance = CaptionAppearance(entered: true)
    private var revision = 0
    private var generation = 0
    private var reveal: Task<Void, Never>?
    private var manualCenter: NSPoint?
    private var pointerDownScreen: NSPoint?
    private var dragStartOffset: NSPoint?
    private var isDragging = false
    private var pendingEntrance = false
    private var anchorRect: CGRect?
    private var face: CaptionHostingView<ReplyCaption>? { contentView as? CaptionHostingView<ReplyCaption> }

    private func bounded(_ center: NSPoint, in area: NSRect) -> NSPoint {
        let x = min(max(center.x - frame.width / 2, area.minX), area.maxX - frame.width)
        let y = min(max(center.y - frame.height / 2, area.minY), area.maxY - frame.height)
        return NSPoint(x: round(x), y: round(y))
    }

    private var target: (point: CGPoint, time: Double)?

    func avoidClick(_ point: CGPoint) {
        target = (point, now())
        guard isVisible, manualCenter == nil, !isDragging, pointerDownScreen == nil, !hover.inside, let screen,
              frame.insetBy(dx: -55, dy: -38).contains(point) else { return }
        place(on: screen)
        choosePosition(on: screen)
    }

    private func place(on display: NSScreen, avoiding window: NSRect? = nil, detail: CaptionDetail? = nil) {
        let area = display.visibleFrame.insetBy(dx: 8, dy: 8)
        if let manualCenter {
            setFrameOrigin(bounded(manualCenter, in: area))
            return
        }
        let mouse = NSEvent.mouseLocation
        let near = NSRect(x: mouse.x - 110, y: mouse.y - 65, width: 220, height: 130)
        let click = target.flatMap { now() - $0.time < 4 ? $0.point : nil }
        let dx = max(0, area.width - frame.width - 32)
        let dy = max(0, area.height - frame.height - 112)
        var best = CGFloat.infinity
        var origin = frame.origin
        // Prefer the margins, then compare whitespace across the usable display.
        for row in 0...10 {
            for column in 0...16 {
                let fx = CGFloat(column) / 16, fy = CGFloat(row) / 10
                let center = NSPoint(
                    x: area.minX + 16 + frame.width / 2 + dx * fx,
                    y: area.minY + 16 + frame.height / 2 + dy * fy
                )
                let rect = NSRect(origin: bounded(center, in: area), size: frame.size)
                var cost = 0.24 * fy + 0.20 * abs(fx - 0.5)
                cost += min(fy, 1 - fy, fx, 1 - fx) * 1.8
                if rect.intersects(near) { cost += 100 }
                if let click, rect.insetBy(dx: -55, dy: -38).contains(click) { cost += 200 }
                if let anchorRect, rect.intersects(anchorRect.insetBy(dx: -8, dy: -8)) { cost += 120 }
                if let window, rect.intersects(window) {
                    let overlap = rect.intersection(window)
                    cost += 1.5 * overlap.width * overlap.height / max(1, rect.width * rect.height)
                }
                if let detail { cost += detail.density(rect.insetBy(dx: -6, dy: -6)) }
                if isVisible, rect.intersects(frame) {
                    let overlap = rect.intersection(frame)
                    cost -= 0.7 * overlap.width * overlap.height / max(1, rect.width * rect.height)
                }
                if cost < best {
                    best = cost
                    origin = rect.origin
                }
            }
        }
        if frame.origin != origin { setFrameOrigin(origin) }
    }

    override func sendEvent(_ event: NSEvent) {
        let mouse = convertPoint(toScreen: event.locationInWindow)
        switch event.type {
        case .leftMouseDown:
            if hover.isOverControl {
                pointerDownScreen = nil
                dragStartOffset = nil
                isDragging = false
                super.sendEvent(event)
                return
            }
            if event.clickCount == 2, let screen {
                manualCenter = nil
                pointerDownScreen = nil
                dragStartOffset = nil
                isDragging = false
                place(on: screen)
                choosePosition(on: screen)
                return
            }
            pointerDownScreen = mouse
            dragStartOffset = NSPoint(x: mouse.x - frame.midX, y: mouse.y - frame.midY)
            isDragging = false
            super.sendEvent(event)
        case .leftMouseDragged:
            guard let down = pointerDownScreen, let offset = dragStartOffset else {
                super.sendEvent(event)
                return
            }
            if !isDragging {
                guard hypot(mouse.x - down.x, mouse.y - down.y) > 3 else {
                    super.sendEvent(event)
                    return
                }
                isDragging = true
            }
            guard let display = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? screen else { return }
            if manualCenter == nil || monitor != nil { stopPlacement() }
            manualCenter = NSPoint(x: mouse.x - offset.x, y: mouse.y - offset.y)
            place(on: display)
        case .leftMouseUp:
            let wasDragging = isDragging
            pointerDownScreen = nil
            dragStartOffset = nil
            isDragging = false
            if wasDragging {
                if let screen, manualCenter != nil { choosePosition(on: screen) }
                return
            }
            super.sendEvent(event)
        default:
            super.sendEvent(event)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        ignoresMouseEvents = false
        hidesOnDeactivate = false
        animationBehavior = .none
        contentView = nil
    }

    private func stopPlacement() {
        revision += 1
        monitor?.cancel()
        monitor = nil
    }

    private func handleDismiss() {
        dismissed = generation
        onDismiss?(generation)
        clear()
    }

    private func presentPanel(animate: Bool) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animate || reduceMotion {
            entrance.entered = true
            alphaValue = 1
            if !isVisible { orderFrontRegardless() }
            return
        }
        entrance.entered = false
        alphaValue = 0
        if !isVisible { orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = 1
        }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
            entrance.entered = true
        }
    }

    func clear() {
        reveal?.cancel()
        reveal = nil
        pointerDownScreen = nil
        dragStartOffset = nil
        isDragging = false
        pendingEntrance = false
        stopPlacement()
        hover.reset()
        entrance.entered = true
        orderOut(nil)
        contentView = nil
    }

    func show(
        _ text: String,
        turn: Int,
        seconds: Double? = nil,
        tone: CaptionTone = .normal,
        actions: [CaptionQuickAction] = [],
        anchor: CGRect
    ) {
        let mid = CGPoint(x: anchor.midX, y: anchor.midY)
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(mid) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(anchor) })
            ?? NSScreen.main
        show(text, turn: turn, screen: targetScreen, seconds: seconds, tone: tone, actions: actions, anchorRect: anchor)
    }

    func show(
        _ text: String,
        turn: Int,
        screen: NSScreen?,
        seconds: Double? = nil,
        tone: CaptionTone = .normal,
        actions: [CaptionQuickAction] = []
    ) {
        show(text, turn: turn, screen: screen, seconds: seconds, tone: tone, actions: actions, anchorRect: nil)
    }

    private func show(
        _ text: String,
        turn: Int,
        screen: NSScreen?,
        seconds: Double?,
        tone: CaptionTone,
        actions: [CaptionQuickAction],
        anchorRect: CGRect?
    ) {
        guard dismissed != turn else { return }
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, let screen = screen ?? NSScreen.main else { return }
        self.anchorRect = anchorRect

        let display = manualCenter.flatMap { point in NSScreen.screens.first { $0.frame.contains(point) } } ?? screen
        if let point = manualCenter, !display.frame.contains(point) { manualCenter = nil }

        let area = display.visibleFrame
        let blocks = CaptionMarkdown.parse(message)
        let hasCode = blocks.contains {
            if case .code = $0 { return true }
            return false
        }
        let isLong = message.count > 220 || message.contains("\n") || hasCode
        let font = hasCode
            ? NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
            : NSFont.systemFont(ofSize: isLong ? 14 : 17.5, weight: isLong ? .medium : .semibold)

        let longestLine = message
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { ceil((String($0) as NSString).size(withAttributes: [.font: font]).width) }
            .max() ?? 0
        let natural = longestLine + (hasCode ? 58 : 38)
        let limit: CGFloat = hasCode
            ? 640
            : (message.count <= 20 ? 240 : (message.count <= 60 ? 350 : (message.count <= 150 ? 480 : 660)))
        var minWidth: CGFloat = 124
        if tone != .normal { minWidth = max(minWidth, 160) }
        if !actions.isEmpty { minWidth = max(minWidth, 240) }
        if hasCode { minWidth = max(minWidth, 300) }
        let width = min(area.width - 56, limit, max(minWidth, natural))

        let maxPanelHeight = min(area.height - 64, isLong ? 580 : (area.height - 48))

        let previous = face?.rootView
        let continuing = generation == turn && previous != nil
        if continuing,
           previous?.message == message,
           previous?.tone == tone,
           previous?.actions == actions,
           seconds == nil {
            return
        }

        let isNewTurn = !continuing
        generation = turn

        let closeHandler: () -> Void = { [weak self] in
            self?.handleDismiss()
        }
        let actionHandler: (String) -> Void = { [weak self] command in
            self?.onQuickAction?(command)
        }

        let fullCaption = ReplyCaption(
            message: message,
            width: width,
            scrollHeight: nil,
            shown: message.count,
            tone: tone,
            actions: actions,
            hover: hover,
            appearance: entrance,
            onClose: closeHandler,
            onAction: actionHandler
        )
        let naturalLayout = CaptionHostingView(rootView: fullCaption)
        let naturalSize = naturalLayout.fittingSize

        let scrollHeight: CGFloat?
        let finalSize: CGSize
        if naturalSize.height > maxPanelHeight {
            let chromeEstimate: CGFloat = 104
                + (tone == .normal ? 0 : 28)
                + (actions.isEmpty ? 0 : 44)
            let cappedScroll = max(140, maxPanelHeight - chromeEstimate)
            scrollHeight = cappedScroll
            let cappedCaption = ReplyCaption(
                message: message,
                width: width,
                scrollHeight: cappedScroll,
                shown: message.count,
                tone: tone,
                actions: actions,
                hover: hover,
                appearance: entrance,
                onClose: closeHandler,
                onAction: actionHandler
            )
            finalSize = CaptionHostingView(rootView: cappedCaption).fittingSize
        } else {
            scrollHeight = nil
            finalSize = naturalSize
        }

        let count = continuing ? min(previous?.shown ?? 0, message.count) : 1
        let caption = ReplyCaption(
            message: message,
            width: width,
            scrollHeight: scrollHeight,
            shown: count,
            tone: tone,
            actions: actions,
            hover: hover,
            appearance: entrance,
            onClose: closeHandler,
            onAction: actionHandler
        )

        let view: CaptionHostingView<ReplyCaption>
        if let existing = face {
            view = existing
            view.rootView = caption
        } else {
            view = CaptionHostingView(rootView: caption)
            view.sizingOptions = []
            contentView = view
        }

        let old = frame
        let w = ceil(finalSize.width)
        let h = min(ceil(finalSize.height), maxPanelHeight + 24)
        setFrame(NSRect(x: old.minX, y: old.minY, width: w, height: h), display: false)

        if continuing, manualCenter == nil {
            setFrameOrigin(bounded(NSPoint(x: old.midX, y: old.minY + h / 2), in: area.insetBy(dx: 8, dy: 8)))
        } else {
            place(on: display)
        }

        if isNewTurn {
            if isVisible {
                pendingEntrance = false
                presentPanel(animate: true)
            } else {
                pendingEntrance = true
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    entrance.entered = false
                    alphaValue = 0
                }
            }
        } else {
            pendingEntrance = false
            entrance.entered = true
            alphaValue = 1
        }

        if !continuing || old != frame { choosePosition(on: display) }

        reveal?.cancel()
        reveal = Task { @MainActor [weak self, weak view] in
            while let view, !Task.isCancelled, view.rootView.shown < view.rootView.message.count {
                try? await Task.sleep(nanoseconds: 26_000_000)
                guard !Task.isCancelled else { return }
                let remaining = view.rootView.message.count - view.rootView.shown
                view.rootView.shown += max(1, remaining / 42)
            }
            if seconds == 0 { return } // Skydive-style: answers, questions, and confirmations stay until dismissed or replaced.
            // A new chunk cancels this task. Allow an interrupted stream to expire too.
            let delay = min(20, max(2, seconds ?? 20))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            while !Task.isCancelled,
                  self?.isDragging == true || self?.pointerDownScreen != nil || self?.hover.inside == true {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !Task.isCancelled, let self, self.generation == turn else { return }
            await NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                self.animator().alphaValue = 0
            }
            guard !Task.isCancelled, self.generation == turn else {
                self.alphaValue = 1
                return
            }
            if self.hover.inside || self.isDragging || self.pointerDownScreen != nil {
                self.alphaValue = 1
                return
            }
            self.clear()
            self.alphaValue = 1
        }
    }

    private func choosePosition(on screen: NSScreen) {
        stopPlacement()
        guard manualCenter == nil, !isDragging, CGPreflightScreenCaptureAccess(),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            if !isVisible {
                let shouldAnimate = pendingEntrance
                pendingEntrance = false
                presentPanel(animate: shouldAnimate)
            }
            return
        }
        let token = revision
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        monitor = Task { @MainActor [weak self] in
            defer {
                if let self, self.revision == token, !self.isVisible, self.contentView != nil {
                    let shouldAnimate = self.pendingEntrance
                    self.pendingEntrance = false
                    self.presentPanel(animate: shouldAnimate)
                }
            }
            guard let source = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  !Task.isCancelled else { return }
            var bounds: NSRect?
            if let pid,
               let front = source.windows.first(where: { $0.isOnScreen && $0.windowLayer == 0 && $0.owningApplication?.processID == pid }),
               let primary = NSScreen.screens.first {
                bounds = NSRect(
                    x: front.frame.minX,
                    y: primary.frame.maxY - front.frame.maxY,
                    width: front.frame.width,
                    height: front.frame.height
                )
            }
            var detail: CaptionDetail?
            if let display = source.displays.first(where: { $0.displayID == id }),
               let own = source.applications.first(where: { $0.processID == ProcessInfo.processInfo.processIdentifier }) {
                let filter = SCContentFilter(display: display, excludingApplications: [own], exceptingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 480
                config.height = max(2, Int(480 * screen.frame.height / screen.frame.width))
                config.showsCursor = false
                if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                   !Task.isCancelled {
                    detail = CaptionDetail(image, screen: screen.frame)
                }
            }
            guard let self, self.revision == token, self.manualCenter == nil, !self.isDragging,
                  self.pointerDownScreen == nil, !self.hover.inside else { return }
            self.place(on: screen, avoiding: bounds, detail: detail)
        }
    }
}

private struct CaptionFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 7
    var verticalSpacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        var totalHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0, rowWidth + horizontalSpacing + size.width > maxWidth {
                totalHeight += rowHeight + verticalSpacing
                totalWidth = max(totalWidth, rowWidth)
                rowWidth = size.width
                rowHeight = size.height
            } else {
                if rowWidth > 0 { rowWidth += horizontalSpacing }
                rowWidth += size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        totalWidth = max(totalWidth, rowWidth)
        totalHeight += rowHeight
        return CGSize(width: totalWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

@MainActor
private final class CaptionButtonHoverState: ObservableObject {
    @Published var isHovered = false
}

@MainActor
private final class CaptionCopyState: ObservableObject {
    @Published var copied = false
    @Published var isHovered = false
    private var resetTask: Task<Void, Never>?

    func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        withAnimation(.easeOut(duration: 0.14)) {
            copied = true
        }
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                self.copied = false
            }
        }
    }

    func cancel() {
        resetTask?.cancel()
        resetTask = nil
    }
}

private struct CaptionCodeCard: View {
    let language: String?
    let bodyText: String
    let controlID: String
    let interactive: Bool
    @ObservedObject var hover: CaptionHover
    @StateObject private var copyState = CaptionCopyState()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language?.isEmpty == false ? language! : "代码")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.56))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(action: { copyState.copy(bodyText) }) {
                    HStack(spacing: 4) {
                        Image(systemName: copyState.copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(copyState.copied ? "已复制" : "复制代码")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(copyState.copied ? Color.mint : Color.white.opacity(copyState.isHovered ? 0.96 : 0.76))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(
                                copyState.copied
                                    ? Color(red: 0.08, green: 0.24, blue: 0.19)
                                    : Color(white: copyState.isHovered ? 0.22 : 0.16)
                            )
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                copyState.copied ? Color.mint.opacity(0.50) : Color.white.opacity(0.12),
                                lineWidth: 0.65
                            )
                    )
                }
                .buttonStyle(.plain)
                .onHover { isOver in
                    copyState.isHovered = isOver
                    if interactive {
                        hover.setControl(controlID, hovered: isOver)
                    }
                }
                .help("复制这段代码")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.5)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(verbatim: bodyText.isEmpty ? " " : bodyText)
                    .font(.system(size: 12.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.94))
                    .lineSpacing(4)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(white: 0.11))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
        )
        .onDisappear {
            copyState.cancel()
            if interactive {
                hover.setControl(controlID, hovered: false)
            }
        }
    }
}

private struct CaptionQuickActionPill: View {
    let action: CaptionQuickAction
    let tone: CaptionTone
    @ObservedObject var hover: CaptionHover
    let onTap: () -> Void
    @StateObject private var buttonHover = CaptionButtonHoverState()

    private var fillColor: Color {
        if action.isPrimary {
            switch tone {
            case .alert:
                return Color.orange.opacity(buttonHover.isHovered ? 0.36 : 0.26)
            case .prompt, .normal:
                return Color.cyan.opacity(buttonHover.isHovered ? 0.34 : 0.24)
            }
        }
        return Color(white: buttonHover.isHovered ? 0.22 : 0.15)
    }

    private var borderColor: Color {
        if action.isPrimary {
            switch tone {
            case .alert:
                return Color.orange.opacity(0.68)
            case .prompt, .normal:
                return Color.cyan.opacity(0.62)
            }
        }
        return Color.white.opacity(buttonHover.isHovered ? 0.30 : 0.18)
    }

    var body: some View {
        Button(action: onTap) {
            Text(action.title)
                .font(.system(size: 12, weight: action.isPrimary ? .semibold : .medium))
                .foregroundStyle(Color.white.opacity(action.isPrimary ? 0.98 : 0.90))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .background(Capsule(style: .continuous).fill(fillColor))
                .overlay(Capsule(style: .continuous).strokeBorder(borderColor, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .scaleEffect(buttonHover.isHovered ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.12), value: buttonHover.isHovered)
        .onHover { isOver in
            buttonHover.isHovered = isOver
            hover.setControl("action-\(action.id)", hovered: isOver)
        }
        .onDisappear {
            hover.setControl("action-\(action.id)", hovered: false)
        }
    }
}

struct ReplyCaption: View {
    @ObservedObject var hover: CaptionHover
    @ObservedObject var appearance: CaptionAppearance
    let message: String
    let width: CGFloat
    let scrollHeight: CGFloat?
    var shown: Int = Int.max
    let tone: CaptionTone
    let actions: [CaptionQuickAction]
    let onClose: (() -> Void)?
    let onAction: ((String) -> Void)?

    @StateObject private var copyAllState = CaptionCopyState()
    @StateObject private var closeState = CaptionButtonHoverState()

    init(
        message: String,
        width: CGFloat,
        scrollHeight: CGFloat? = nil,
        shown: Int = Int.max,
        tone: CaptionTone = .normal,
        actions: [CaptionQuickAction] = [],
        hover: CaptionHover = CaptionHover(),
        appearance: CaptionAppearance = CaptionAppearance(entered: true),
        onClose: (() -> Void)? = nil,
        onAction: ((String) -> Void)? = nil
    ) {
        self.message = message
        self.width = width
        self.scrollHeight = scrollHeight
        self.shown = shown
        self.tone = tone
        self.actions = actions
        self.hover = hover
        self.appearance = appearance
        self.onClose = onClose
        self.onAction = onAction
    }

    private var visibleText: String {
        shown >= message.count ? message : String(message.prefix(shown))
    }

    private var fullBlocks: [CaptionMarkdown.Block] {
        CaptionMarkdown.parse(message)
    }

    private var visibleBlocks: [CaptionMarkdown.Block] {
        shown >= message.count ? fullBlocks : CaptionMarkdown.parse(visibleText)
    }

    private var hasCodeBlock: Bool {
        fullBlocks.contains {
            if case .code = $0 { return true }
            return false
        }
    }

    private var isLong: Bool {
        message.count > 220 || message.contains("\n") || hasCodeBlock
    }

    private var borderColor: Color {
        switch tone {
        case .normal:
            return Color.white.opacity(0.10)
        case .prompt:
            return Color.cyan.opacity(0.55)
        case .alert:
            return Color.orange.opacity(0.75)
        }
    }

    private var borderLineWidth: CGFloat {
        tone == .normal ? 0.75 : 0.85
    }

    @ViewBuilder
    private var toneBadge: some View {
        switch tone {
        case .normal:
            EmptyView()
        case .prompt:
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                Text("等待回应")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Color.cyan.opacity(0.96))
            .padding(.horizontal, 8.5)
            .padding(.vertical, 3.5)
            .background(Capsule(style: .continuous).fill(Color.cyan.opacity(0.16)))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.cyan.opacity(0.36), lineWidth: 0.7))
        case .alert:
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("提醒")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Color.orange.opacity(0.98))
            .padding(.horizontal, 8.5)
            .padding(.vertical, 3.5)
            .background(Capsule(style: .continuous).fill(Color.orange.opacity(0.18)))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.orange.opacity(0.42), lineWidth: 0.7))
        }
    }

    @ViewBuilder
    private func renderBlocks(_ blocks: [CaptionMarkdown.Block], interactive: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                switch block {
                case .prose(let text):
                    Text(verbatim: text)
                        .font(.system(size: isLong ? 14 : 17.5, weight: isLong ? .medium : .semibold))
                        .foregroundStyle(Color.white.opacity(0.96))
                        .multilineTextAlignment(.leading)
                        .lineSpacing(isLong ? 5 : 8)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let language, let body):
                    CaptionCodeCard(
                        language: language,
                        bodyText: body,
                        controlID: "code-copy-\(index)",
                        interactive: interactive,
                        hover: hover
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var messageContent: some View {
        if shown >= message.count {
            renderBlocks(visibleBlocks, interactive: true)
        } else if !hasCodeBlock, fullBlocks.count == 1 {
            (Text(verbatim: visibleText) + Text(verbatim: String(message.dropFirst(shown))).foregroundColor(.clear))
                .font(.system(size: isLong ? 14 : 17.5, weight: isLong ? .medium : .semibold))
                .foregroundStyle(Color.white.opacity(0.96))
                .multilineTextAlignment(.leading)
                .lineSpacing(isLong ? 5 : 8)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ZStack(alignment: .topLeading) {
                renderBlocks(fullBlocks, interactive: false)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                renderBlocks(visibleBlocks, interactive: true)
            }
        }
    }

    private var hoverActionBar: some View {
        HStack(spacing: 8) {
            Button(action: { onClose?() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(closeState.isHovered ? 0.96 : 0.72))
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(Color(white: closeState.isHovered ? 0.22 : 0.16))
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(closeState.isHovered ? 0.22 : 0.12), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.28), radius: 5, x: 0, y: 2)
            }
            .buttonStyle(.plain)
            .onHover { isOver in
                closeState.isHovered = isOver
                hover.setControl("close", hovered: isOver)
            }
            .help("关闭这条字幕")

            Spacer(minLength: 8)

            Button(action: { copyAllState.copy(message) }) {
                HStack(spacing: 4) {
                    Image(systemName: copyAllState.copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(copyAllState.copied ? "已复制" : "复制")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(copyAllState.copied ? Color.mint : Color.white.opacity(copyAllState.isHovered ? 0.98 : 0.80))
                .padding(.horizontal, 8.5)
                .frame(height: 22)
                .background(
                    Capsule(style: .continuous)
                        .fill(
                            copyAllState.copied
                                ? Color(red: 0.08, green: 0.24, blue: 0.19)
                                : Color(white: copyAllState.isHovered ? 0.22 : 0.16)
                        )
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            copyAllState.copied ? Color.mint.opacity(0.55) : Color.white.opacity(copyAllState.isHovered ? 0.22 : 0.12),
                            lineWidth: 0.75
                        )
                )
                .shadow(color: .black.opacity(0.28), radius: 5, x: 0, y: 2)
            }
            .buttonStyle(.plain)
            .onHover { isOver in
                copyAllState.isHovered = isOver
                hover.setControl("copy-all", hovered: isOver)
            }
            .help("复制整条回复")
        }
        .frame(width: width)
        .opacity(hover.inside ? 1 : 0)
        .offset(y: hover.inside ? 0 : 3)
        .allowsHitTesting(hover.inside)
        .animation(.easeOut(duration: 0.15), value: hover.inside)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            hoverActionBar

            VStack(alignment: .leading, spacing: 10) {
                if tone != .normal {
                    toneBadge
                }

                Group {
                    if let scrollHeight {
                        ScrollView(.vertical, showsIndicators: true) {
                            messageContent
                        }
                        .frame(height: scrollHeight)
                    } else {
                        messageContent
                    }
                }

                if !actions.isEmpty {
                    CaptionFlowLayout(horizontalSpacing: 7, verticalSpacing: 7) {
                        ForEach(actions) { action in
                            CaptionQuickActionPill(
                                action: action,
                                tone: tone,
                                hover: hover,
                                onTap: { onAction?(action.command) }
                            )
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
            .frame(width: width, alignment: .leading)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 21, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: borderLineWidth)
            )
            .shadow(color: .black.opacity(0.32), radius: 14, x: 0, y: 5)
            .help("拖动调整位置，双击恢复自动选位")
        }
        .scaleEffect(appearance.entered ? 1.0 : 0.96, anchor: .center)
        .offset(y: appearance.entered ? 0 : 6)
        .padding(.top, 6)
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .contentShape(Rectangle())
        .onHover { hover.inside = $0 }
        .onDisappear {
            copyAllState.cancel()
            hover.setControl("close", hovered: false)
            hover.setControl("copy-all", hovered: false)
        }
    }
}
