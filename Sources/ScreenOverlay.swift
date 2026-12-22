import AppKit
import AVFoundation
import SwiftUI

enum HaloTone: Equatable, Sendable {
    case targeting, success, retry

    var defaultDuration: Double {
        switch self {
        case .targeting: return 0.42
        case .success: return 0.55
        case .retry: return 0.75
        }
    }
}

struct TargetHaloItem: Identifiable {
    let id = UUID()
    let rect: CGRect // Cocoa screen coordinates
    let tone: HaloTone
    let label: String
}

enum AnnotationDrawGeometry {
    static let defaultShaftLength: CGFloat = 86
    static let targetEdgePadding: CGFloat = 4
    static let minExplicitDistance: CGFloat = 8
    static let boundsInset: CGFloat = 8

    /// Computes start (`from`) and end (`to`) endpoints in Cocoa screen coordinates (Y-up).
    /// - When both `explicitFrom` and `explicitTo` are provided and distinct (`hypot >= 8`),
    ///   clamps both inside `bounds.insetBy(dx: 8, dy: 8)` (when `bounds` is wide enough).
    /// - Otherwise selects an open-space direction (checking left, top, right, bottom in order
    ///   and picking the direction with the most room inside `bounds`) so `to` lands 4 pt outside
    ///   the corresponding edge of `target` and `from` sits ~86 pt away without clipping off-screen.
    static func arrowEndpoints(
        target: CGRect,
        explicitFrom: CGPoint?,
        explicitTo: CGPoint?,
        bounds: CGRect
    ) -> (from: CGPoint, to: CGPoint) {
        let rect = target.standardized
        let frame = bounds.standardized
        let safe: CGRect
        if frame.width > boundsInset * 2 && frame.height > boundsInset * 2 {
            safe = frame.insetBy(dx: boundsInset, dy: boundsInset)
        } else if !frame.isEmpty {
            safe = frame
        } else {
            safe = CGRect(x: -1_000_000, y: -1_000_000, width: 2_000_000, height: 2_000_000)
        }

        func clamp(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: min(max(point.x, safe.minX), safe.maxX),
                y: min(max(point.y, safe.minY), safe.maxY)
            )
        }

        if let explicitFrom, let explicitTo,
           explicitFrom.x.isFinite, explicitFrom.y.isFinite,
           explicitTo.x.isFinite, explicitTo.y.isFinite {
            let dist = hypot(explicitTo.x - explicitFrom.x, explicitTo.y - explicitFrom.y)
            if dist >= minExplicitDistance {
                return (from: clamp(explicitFrom), to: clamp(explicitTo))
            }
        }

        struct Candidate {
            let room: CGFloat
            let from: CGPoint
            let to: CGPoint
        }

        let pad = targetEdgePadding
        let shaft = defaultShaftLength
        // Cocoa coordinates: +X is right, +Y is UP (maxY is top, minY is bottom).
        let candidates: [Candidate] = [
            // 1. Left
            Candidate(
                room: rect.minX - safe.minX,
                from: CGPoint(x: rect.minX - pad - shaft, y: rect.midY),
                to: CGPoint(x: rect.minX - pad, y: rect.midY)
            ),
            // 2. Top
            Candidate(
                room: safe.maxY - rect.maxY,
                from: CGPoint(x: rect.midX, y: rect.maxY + pad + shaft),
                to: CGPoint(x: rect.midX, y: rect.maxY + pad)
            ),
            // 3. Right
            Candidate(
                room: safe.maxX - rect.maxX,
                from: CGPoint(x: rect.maxX + pad + shaft, y: rect.midY),
                to: CGPoint(x: rect.maxX + pad, y: rect.midY)
            ),
            // 4. Bottom
            Candidate(
                room: rect.minY - safe.minY,
                from: CGPoint(x: rect.midX, y: rect.minY - pad - shaft),
                to: CGPoint(x: rect.midX, y: rect.minY - pad)
            )
        ]

        var best = candidates[0]
        for candidate in candidates.dropFirst() where candidate.room > best.room {
            best = candidate
        }
        return (from: clamp(best.from), to: clamp(best.to))
    }
}

struct ScreenAnnotationItem: Identifiable, Equatable {
    let id = UUID()
    let rect: CGRect // Cocoa screen coordinates
    let label: String
    let circle: Bool
    let shape: String // "box", "circle", "arrow", "line"
    let fromPoint: CGPoint? // Optional explicit tail/start in Cocoa screen coordinates
    let toPoint: CGPoint? // Optional explicit tip/end in Cocoa screen coordinates

    init(
        rect: CGRect,
        label: String,
        circle: Bool,
        fromPoint: CGPoint? = nil,
        toPoint: CGPoint? = nil
    ) {
        self.rect = rect
        self.label = label
        self.circle = circle
        self.shape = circle ? "circle" : "box"
        self.fromPoint = fromPoint
        self.toPoint = toPoint
    }

    init(
        rect: CGRect,
        label: String,
        shape: String = "box",
        fromPoint: CGPoint? = nil,
        toPoint: CGPoint? = nil
    ) {
        let normalized = shape.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolved = normalized.isEmpty ? "box" : normalized
        self.rect = rect
        self.label = label
        self.circle = (resolved == "circle")
        self.shape = resolved
        self.fromPoint = fromPoint
        self.toPoint = toPoint
    }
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
    @Published var targetHalos: [TargetHaloItem] = []
    var targetHaloDurations: [UUID: Double] = [:]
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
                if item.shape == "arrow" || item.shape == "line" {
                    let endpoints = AnnotationDrawGeometry.arrowEndpoints(
                        target: item.rect,
                        explicitFrom: item.fromPoint,
                        explicitTo: item.toPoint,
                        bounds: state.screenFrame
                    )
                    GuideVectorAnnotationView(
                        from: localPoint(endpoints.from),
                        to: localPoint(endpoints.to),
                        label: item.label,
                        isArrow: item.shape == "arrow",
                        pulse: state.pulse,
                        canvasSize: state.screenFrame.size
                    )
                } else {
                    let r = localRect(item.rect)
                    let labelAbove = r.minY > 44
                    ZStack(alignment: .topLeading) {
                        if item.circle || item.shape == "circle" {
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

            ForEach(state.targetHalos) { halo in
                TargetHaloView(
                    item: halo,
                    localRect: localRect(halo.rect),
                    screenWidth: state.screenFrame.width,
                    duration: state.targetHaloDurations[halo.id] ?? halo.tone.defaultDuration
                )
            }

            ForEach(state.ripples) { ripple in
                let p = localPoint(ripple.point)
                ClickRippleView(secondary: ripple.secondary)
                    .position(x: p.x, y: p.y)
            }
        }
        .frame(width: state.screenFrame.width, height: state.screenFrame.height)
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                state.pulse = true
            }
        }
    }
}

private struct GuideVectorAnnotationView: View {
    let from: CGPoint
    let to: CGPoint
    let label: String
    let isArrow: Bool
    let pulse: Bool
    let canvasSize: CGSize

    private var gradientStart: UnitPoint {
        UnitPoint(
            x: min(1, max(0, from.x / max(1, canvasSize.width))),
            y: min(1, max(0, from.y / max(1, canvasSize.height)))
        )
    }

    private var gradientEnd: UnitPoint {
        UnitPoint(
            x: min(1, max(0, to.x / max(1, canvasSize.width))),
            y: min(1, max(0, to.y / max(1, canvasSize.height)))
        )
    }

    private var labelAnchor: CGPoint {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let len = max(1, hypot(dx, dy))
        // Step slightly behind the tail along the inverse vector, then nudge clear vertically.
        let backX = from.x - (dx / len) * 18
        let backY = from.y - (dy / len) * 18
        let verticalNudge: CGFloat = abs(dy) < abs(dx) * 0.45 ? (from.y > 46 ? -22 : 22) : 0
        let rawX = backX
        let rawY = backY + verticalNudge
        let padX: CGFloat = min(92, max(24, canvasSize.width * 0.14))
        let padY: CGFloat = 22
        let clampedX = min(max(rawX, padX), max(padX, canvasSize.width - padX))
        let clampedY = min(max(rawY, padY), max(padY, canvasSize.height - padY))
        return CGPoint(x: clampedX, y: clampedY)
    }

    var body: some View {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let len = hypot(dx, dy)

        ZStack(alignment: .topLeading) {
            if isArrow {
                // Subtle luminous pulsing tip halo ring at `to`
                Circle()
                    .fill(Color.cyan.opacity(pulse ? 0.18 : 0.10))
                    .overlay(
                        Circle()
                            .stroke(
                                LinearGradient(colors: [Color.cyan, Color.blue], startPoint: .topLeading, endPoint: .bottomTrailing),
                                lineWidth: pulse ? 2.4 : 1.5
                            )
                    )
                    .frame(width: pulse ? 24 : 16, height: pulse ? 24 : 16)
                    .shadow(color: Color.cyan.opacity(0.70), radius: pulse ? 8 : 4)
                    .position(x: to.x, y: to.y)

                if len >= 2 {
                    let mid = CGPoint(x: (from.x + to.x) * 0.5, y: (from.y + to.y) * 0.5)
                    let rawNX = -dy / len
                    let rawNY = dx / len
                    // Prefer a graceful gentle upward arch for horizontal arrows.
                    let flip: CGFloat = rawNY > 0 ? -1 : 1
                    let nx = rawNX * flip
                    let ny = rawNY * flip
                    let bow = min(14.0, len * 0.10)
                    let control = CGPoint(x: mid.x + nx * bow, y: mid.y + ny * bow)

                    // Arrival tangent at t = 1 of quadratic Bezier B(t) is (to - control).
                    let tx = to.x - control.x
                    let ty = to.y - control.y
                    let tLen = max(0.001, hypot(tx, ty))
                    let ux = tx / tLen
                    let uy = ty / tLen
                    let px = -uy
                    let py = ux

                    let headLength: CGFloat = min(14.0, max(9.0, len * 0.28))
                    let headHalfWidth: CGFloat = headLength * 0.48
                    let shaftEnd = CGPoint(
                        x: to.x - ux * (headLength * 0.72),
                        y: to.y - uy * (headLength * 0.72)
                    )
                    let baseCenter = CGPoint(
                        x: to.x - ux * headLength,
                        y: to.y - uy * headLength
                    )
                    let leftWing = CGPoint(
                        x: baseCenter.x + px * headHalfWidth,
                        y: baseCenter.y + py * headHalfWidth
                    )
                    let rightWing = CGPoint(
                        x: baseCenter.x - px * headHalfWidth,
                        y: baseCenter.y - py * headHalfWidth
                    )
                    let notch = CGPoint(
                        x: to.x - ux * (headLength * 0.78),
                        y: to.y - uy * (headLength * 0.78)
                    )

                    // Smooth curved glowing cyan-blue shaft
                    Path { path in
                        path.move(to: from)
                        path.addQuadCurve(to: shaftEnd, control: control)
                    }
                    .stroke(
                        LinearGradient(
                            colors: [Color.cyan.opacity(0.84), Color.cyan, Color.blue],
                            startPoint: gradientStart,
                            endPoint: gradientEnd
                        ),
                        style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: Color.cyan.opacity(0.68), radius: 6, y: 1)

                    // Filled triangular arrowhead aligned along arrival tangent
                    Path { path in
                        path.move(to: to)
                        path.addLine(to: leftWing)
                        path.addLine(to: notch)
                        path.addLine(to: rightWing)
                        path.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: [Color.cyan, Color.blue],
                            startPoint: gradientStart,
                            endPoint: gradientEnd
                        )
                    )
                    .shadow(color: Color.cyan.opacity(0.78), radius: 6, y: 1)
                }
            } else {
                // Clean glowing connector line with rounded end dots
                Path { path in
                    path.move(to: from)
                    path.addLine(to: to)
                }
                .stroke(
                    LinearGradient(
                        colors: [Color.cyan, Color.blue],
                        startPoint: gradientStart,
                        endPoint: gradientEnd
                    ),
                    style: StrokeStyle(lineWidth: 3.0, lineCap: .round, lineJoin: .round)
                )
                .shadow(color: Color.cyan.opacity(0.65), radius: 6, y: 1)

                ForEach([0, 1], id: \.self) { idx in
                    let pt = idx == 0 ? from : to
                    Circle()
                        .fill(Color.white.opacity(0.92))
                        .overlay(
                            Circle()
                                .stroke(idx == 0 ? Color.cyan : Color.blue, lineWidth: 2.0)
                        )
                        .frame(width: 8.5, height: 8.5)
                        .shadow(color: Color.cyan.opacity(0.75), radius: 5)
                        .position(x: pt.x, y: pt.y)
                }
            }

            if !label.isEmpty {
                let anchor = labelAnchor
                Text(label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(Color(red: 0.08, green: 0.11, blue: 0.17).opacity(0.88))
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        LinearGradient(
                                            colors: [Color.cyan.opacity(0.85), Color.blue.opacity(0.65)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        lineWidth: 1.0
                                    )
                            )
                    )
                    .shadow(color: .black.opacity(0.38), radius: 6, y: 2)
                    .position(x: anchor.x, y: anchor.y)
            }
        }
        .allowsHitTesting(false)
    }
}

@MainActor
private final class TargetHaloAnim: ObservableObject {
    @Published var entered = false
    @Published var fadingOut = false
    @Published var retryPulse = false
}

private struct TargetHaloView: View {
    let item: TargetHaloItem
    let localRect: CGRect
    let screenWidth: CGFloat
    let duration: Double

    @StateObject private var anim = TargetHaloAnim()

    private var strokeColors: [Color] {
        switch item.tone {
        case .targeting: return [Color.cyan, Color.blue]
        case .success: return [Color.mint, Color.green]
        case .retry: return [Color.yellow, Color.orange]
        }
    }

    private var fillColor: Color {
        switch item.tone {
        case .targeting: return Color.cyan.opacity(0.10)
        case .success: return Color.mint.opacity(0.11)
        case .retry: return Color.orange.opacity(0.11)
        }
    }

    private var glowColor: Color {
        switch item.tone {
        case .targeting: return Color.cyan.opacity(0.65)
        case .success: return Color.mint.opacity(0.75)
        case .retry: return Color.orange.opacity(0.72)
        }
    }

    private var pillBorderColor: Color {
        switch item.tone {
        case .targeting: return Color.cyan.opacity(0.72)
        case .success: return Color.mint.opacity(0.80)
        case .retry: return Color.orange.opacity(0.82)
        }
    }

    var body: some View {
        let boxWidth = max(14, localRect.width + 6)
        let boxHeight = max(14, localRect.height + 6)
        let currentScale: CGFloat = {
            if !anim.entered { return item.tone == .success ? 0.94 : 1.06 }
            if anim.fadingOut { return 1.02 }
            if item.tone == .retry && anim.retryPulse { return 1.035 }
            return 1.0
        }()
        let currentOpacity: Double = anim.fadingOut ? 0.0 : (anim.entered ? 1.0 : 0.0)
        let strokeWidth: CGFloat = {
            if anim.fadingOut { return 1.5 }
            if item.tone == .retry && anim.retryPulse { return 3.2 }
            return 2.2
        }()
        let labelAbove = localRect.minY > 34

        ZStack(alignment: .topLeading) {
            ZStack {
                if item.tone == .retry {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.orange.opacity(anim.retryPulse ? 0.45 : 0.0), lineWidth: anim.retryPulse ? 5.0 : 1.5)
                        .blur(radius: 3)
                        .scaleEffect(anim.retryPulse ? 1.06 : 1.0)
                }

                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fillColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(
                                LinearGradient(colors: strokeColors, startPoint: .topLeading, endPoint: .bottomTrailing),
                                lineWidth: strokeWidth
                            )
                    )
                    .shadow(color: glowColor, radius: item.tone == .retry && anim.retryPulse ? 11 : 7)

                if item.tone == .success {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color.mint, Color(red: 0.06, green: 0.16, blue: 0.12))
                        .shadow(color: Color.green.opacity(0.85), radius: 6)
                        .scaleEffect(anim.entered && !anim.fadingOut ? 1.0 : 0.6)
                        .offset(x: boxWidth / 2 - 2, y: -boxHeight / 2 + 2)
                }
            }
            .frame(width: boxWidth, height: boxHeight)
            .scaleEffect(currentScale)
            .position(x: localRect.midX, y: localRect.midY)

            if !item.label.isEmpty {
                Text(item.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(Color(red: 0.08, green: 0.11, blue: 0.17).opacity(0.86))
                            .overlay(Capsule().strokeBorder(pillBorderColor, lineWidth: 0.9))
                    )
                    .shadow(color: .black.opacity(0.32), radius: 5, y: 1.5)
                    .position(
                        x: min(max(localRect.midX, 72), max(72, screenWidth - 72)),
                        y: labelAbove ? (localRect.minY - 17) : (localRect.maxY + 17)
                    )
            }
        }
        .opacity(currentOpacity)
        .allowsHitTesting(false)
        .task {
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if reduceMotion {
                anim.entered = true
                let hold = max(0.04, duration * 0.65)
                try? await Task.sleep(nanoseconds: UInt64(hold * 1e9))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: max(0.05, duration * 0.30))) {
                    anim.fadingOut = true
                }
                return
            }

            withAnimation(.spring(response: 0.16, dampingFraction: 0.80)) {
                anim.entered = true
            }

            if item.tone == .retry {
                let pulseStep = max(0.08, duration * 0.22)
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: pulseStep)) {
                    anim.retryPulse = true
                }
                try? await Task.sleep(nanoseconds: UInt64(pulseStep * 1e9))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: pulseStep)) {
                    anim.retryPulse = false
                }
                let fadeDur = max(0.08, duration * 0.26)
                let remaining = max(0.02, duration - 0.10 - pulseStep * 2 - fadeDur)
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1e9))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: fadeDur)) {
                    anim.fadingOut = true
                }
            } else {
                let hold = max(0.06, duration * 0.58)
                try? await Task.sleep(nanoseconds: UInt64(hold * 1e9))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: max(0.08, duration * 0.38))) {
                    anim.fadingOut = true
                }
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
    private var haloTasks: [UUID: Task<Void, Never>] = [:]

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

    private func screenFrame(containing rect: CGRect) -> CGRect {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return match.frame
        }
        if let best = NSScreen.screens.max(by: {
            let a = $0.frame.intersection(rect)
            let b = $1.frame.intersection(rect)
            let areaA = a.isNull ? 0 : a.width * a.height
            let areaB = b.isNull ? 0 : b.width * b.height
            return areaA < areaB
        }), !best.frame.intersection(rect).isNull {
            return best.frame
        }
        return NSScreen.screens.first?.frame ?? frame
    }

    private func syncScreen(containing rect: CGRect) {
        let target = screenFrame(containing: rect)
        if state.screenFrame != target || frame != target {
            state.screenFrame = target
            setFrame(target, display: false)
        }
    }

    @MainActor
    func showTargetHalo(rect: CGRect, tone: HaloTone, label: String = "", duration: Double? = nil) {
        let normalized = rect.standardized
        syncScreen(containing: normalized)
        let effectiveDuration = max(0.08, duration ?? tone.defaultDuration)
        let item = TargetHaloItem(rect: normalized, tone: tone, label: label)
        state.targetHaloDurations[item.id] = effectiveDuration
        state.targetHalos.append(item)
        if state.targetHalos.count > 12 {
            let dropped = state.targetHalos.removeFirst()
            haloTasks.removeValue(forKey: dropped.id)?.cancel()
            state.targetHaloDurations.removeValue(forKey: dropped.id)
        }
        ignoresMouseEvents = true
        orderFrontRegardless()
        let id = item.id
        haloTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(effectiveDuration * 1e9))
            guard let self, !Task.isCancelled else { return }
            self.haloTasks.removeValue(forKey: id)
            self.state.targetHaloDurations.removeValue(forKey: id)
            self.state.targetHalos.removeAll { $0.id == id }
            self.hideIfIdle()
        }
    }

    func clearTargetHalos() {
        for task in haloTasks.values {
            task.cancel()
        }
        haloTasks.removeAll()
        state.targetHaloDurations.removeAll()
        guard !state.targetHalos.isEmpty else { return }
        state.targetHalos = []
        hideIfIdle()
    }

    func showAnnotations(_ items: [ScreenAnnotationItem], duration: Double = 9.0) {
        clearTask?.cancel()
        clearTask = nil
        if let first = items.first {
            syncScreen(containing: first.rect)
        } else {
            syncScreen()
        }
        state.annotations = items
        guard !items.isEmpty else {
            hideIfIdle()
            return
        }
        ignoresMouseEvents = true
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
        if state.annotations.isEmpty && state.targetHalos.isEmpty && state.ripples.isEmpty && state.dragTrail == nil && state.cursorTrail.isEmpty {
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
        if event.type == .scrollWheel && !event.momentumPhase.isEmpty {return}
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
