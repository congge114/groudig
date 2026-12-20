import AppKit
import ApplicationServices
import SwiftUI

@MainActor
private final class HexFlightState: ObservableObject {
    @Published var screenFrame: CGRect = .zero
    @Published var point: CGPoint = .zero // Cocoa screen coordinates
    @Published var trail: [CGPoint] = [] // Cocoa screen coordinates
    @Published var scale: CGFloat = 1.0
    @Published var rotation: Double = 0.0
    @Published var opacity: Double = 0.0
    @Published var glow: Double = 0.7
}

private struct HexFlightCanvas: View {
    @ObservedObject var state: HexFlightState

    private func local(_ cocoa: CGPoint) -> CGPoint {
        CGPoint(
            x: cocoa.x - state.screenFrame.minX,
            y: state.screenFrame.maxY - cocoa.y
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if state.trail.count >= 2 {
                Path { path in
                    let pts = state.trail.map(local)
                    path.move(to: pts[0])
                    for p in pts.dropFirst() {
                        path.addLine(to: p)
                    }
                }
                .stroke(
                    LinearGradient(
                        colors: [Color.cyan.opacity(0.0), Color.cyan.opacity(0.32 * state.opacity), Color.blue.opacity(0.65 * state.opacity)],
                        startPoint: .bottom,
                        endPoint: .top
                    ),
                    style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
                )
                .blur(radius: 4)
            }

            let center = local(state.point)
            FlowFrame(size: 52, active: true, light: state.glow, opaque: false)
                .scaleEffect(state.scale)
                .rotationEffect(.degrees(state.rotation))
                .opacity(state.opacity)
                .shadow(color: Color.cyan.opacity(0.45 * state.opacity), radius: 12, y: 2)
                .position(x: center.x, y: center.y)
        }
        .frame(width: state.screenFrame.width, height: state.screenFrame.height)
    }
}

/// Skydive-inspired curved launch/dismiss animation for Groudig's hexagonal crystal icon
/// arcing out from the macOS Dock to the floating strip and curving smoothly back on dismiss.
@MainActor
final class HexFlight: NSPanel {
    static let shared = HexFlight()
    private let state = HexFlightState()
    private var task: Task<Void, Never>?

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
        let host = NSHostingView(rootView: HexFlightCanvas(state: state))
        host.sizingOptions = []
        contentView = host
    }

    private func dockAnchor(for screen: NSScreen) -> CGPoint {
        // Prefer the actual Groudig Dock icon center via Dock Accessibility when available.
        if AXIsProcessTrusted(),
           let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
           let primary = NSScreen.screens.first {
            let root = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.18)
            var listRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(root, kAXChildrenAttribute as CFString, &listRef) == .success,
               let lists = listRef as? [AXUIElement] {
                for container in lists {
                    var itemsRef: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(container, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                          let items = itemsRef as? [AXUIElement] else { continue }
                    for item in items {
                        var titleRef: CFTypeRef?
                        guard AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &titleRef) == .success,
                              let title = titleRef as? String,
                              title.localizedCaseInsensitiveContains("Groudig") else { continue }
                        var posRef: CFTypeRef?
                        var sizeRef: CFTypeRef?
                        var origin = CGPoint.zero
                        var extent = CGSize.zero
                        if AXUIElementCopyAttributeValue(item, kAXPositionAttribute as CFString, &posRef) == .success,
                           AXUIElementCopyAttributeValue(item, kAXSizeAttribute as CFString, &sizeRef) == .success,
                           let posVal = posRef, let sizeVal = sizeRef,
                           CFGetTypeID(posVal) == AXValueGetTypeID(), CFGetTypeID(sizeVal) == AXValueGetTypeID(),
                           AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
                           AXValueGetValue(sizeVal as! AXValue, .cgSize, &extent),
                           extent.width > 10, extent.height > 10 {
                            let pt = CGPoint(x: origin.x + extent.width / 2, y: primary.frame.maxY - origin.y - extent.height / 2)
                            if screen.frame.insetBy(dx: -40, dy: -40).contains(pt) {
                                return pt
                            }
                        }
                    }
                }
            }
        }

        // Graceful fallback aligned to macOS Dock orientation.
        let orientation = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") ?? "bottom"
        switch orientation {
        case "left":
            return CGPoint(x: screen.frame.minX + 34, y: screen.frame.midY)
        case "right":
            return CGPoint(x: screen.frame.maxX - 34, y: screen.frame.midY)
        default:
            return CGPoint(x: screen.frame.midX, y: screen.frame.minY + 34)
        }
    }

    private func cubicBezier(_ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p3: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1 - t
        let uu = u * u
        let tt = t * t
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * c1.x + 3 * u * tt * c2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * c1.y + 3 * u * tt * c2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
    }

    private func makeArc(from start: CGPoint, to end: CGPoint, entering: Bool, screen: NSScreen) -> (CGPoint, CGPoint) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let sweepDirection: CGFloat = {
            if abs(dx) > 90 { return dx > 0 ? -1 : 1 }
            return entering ? 1 : -1
        }()
        let lateral = min(210, max(125, screen.frame.width * 0.13)) * sweepDirection
        let c1 = CGPoint(
            x: start.x + dx * 0.20 + lateral,
            y: start.y + dy * 0.36
        )
        let c2 = CGPoint(
            x: start.x + dx * 0.78 + lateral * 0.48,
            y: start.y + dy * 0.88 + (entering ? 18 : -16)
        )
        return (c1, c2)
    }

    func flyIn(
        to target: CGPoint,
        on display: NSScreen? = nil,
        onProgress: ((Double) -> Void)? = nil,
        completion: (() -> Void)? = nil
    ) {
        task?.cancel()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let screen = display ?? NSScreen.main ?? NSScreen.screens.first else {
            orderOut(nil)
            onProgress?(1.0)
            completion?()
            return
        }
        let start = dockAnchor(for: screen)
        let (c1, c2) = makeArc(from: start, to: target, entering: true, screen: screen)
        state.screenFrame = screen.frame
        setFrame(screen.frame, display: false)
        state.trail = []
        state.point = start
        state.scale = 0.56
        state.rotation = -26
        state.opacity = 0.25
        state.glow = 0.95
        orderFrontRegardless()

        let duration = 0.48
        let began = now()
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let raw = min(1.0, (now() - began) / duration)
                let eased = 1.0 - pow(1.0 - raw, 3.0)
                let pt = self.cubicBezier(start, c1, c2, target, t: CGFloat(eased))
                self.state.point = pt
                self.state.trail.append(pt)
                if self.state.trail.count > 16 { self.state.trail.removeFirst() }
                let swell = sin(raw * .pi) * 0.18
                self.state.scale = CGFloat(0.56 + 0.44 * eased + swell)
                self.state.rotation = -26.0 * (1.0 - eased)
                self.state.glow = 0.55 + 0.45 * sin(raw * .pi)
                self.state.opacity = raw < 0.84 ? min(1.0, 0.25 + raw * 3.0) : max(0.0, (1.0 - raw) / 0.16)
                onProgress?(raw)
                if raw >= 1.0 {
                    self.state.trail = []
                    self.state.opacity = 0
                    self.orderOut(nil)
                    completion?()
                    return
                }
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
    }

    func flyOut(
        from start: CGPoint,
        on display: NSScreen? = nil,
        completion: (() -> Void)? = nil
    ) {
        task?.cancel()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let screen = display ?? NSScreen.main ?? NSScreen.screens.first else {
            orderOut(nil)
            completion?()
            return
        }
        let end = dockAnchor(for: screen)
        let (c1, c2) = makeArc(from: start, to: end, entering: false, screen: screen)
        state.screenFrame = screen.frame
        setFrame(screen.frame, display: false)
        state.trail = [start]
        state.point = start
        state.scale = 1.0
        state.rotation = 0
        state.opacity = 1.0
        state.glow = 0.85
        orderFrontRegardless()

        let duration = 0.44
        let began = now()
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let raw = min(1.0, (now() - began) / duration)
                let eased = raw < 0.5 ? 2 * raw * raw : 1 - pow(-2 * raw + 2, 2) / 2
                let pt = self.cubicBezier(start, c1, c2, end, t: CGFloat(eased))
                self.state.point = pt
                self.state.trail.append(pt)
                if self.state.trail.count > 16 { self.state.trail.removeFirst() }
                let swell = sin(raw * .pi) * 0.10
                self.state.scale = CGFloat(1.0 - 0.58 * eased + swell)
                self.state.rotation = 24.0 * eased
                self.state.glow = 0.85 * (1.0 - raw * 0.6)
                self.state.opacity = raw < 0.72 ? 1.0 : max(0.0, (1.0 - raw) / 0.28)
                if raw >= 1.0 {
                    self.state.trail = []
                    self.state.opacity = 0
                    self.orderOut(nil)
                    completion?()
                    return
                }
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
    }
}
