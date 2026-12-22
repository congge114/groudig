import SwiftUI

enum OrbVisualState: Equatable, Sendable {
    case idle
    case listening
    case thinking
    case acting
    case attention
}

struct VoiceOrb: View {
    let size: CGFloat
    let active: Bool
    let power: Double
    var state: OrbVisualState? = nil

    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(size: CGFloat, active: Bool = false, power: Double = 0, state: OrbVisualState? = nil) {
        self.size = size
        self.active = active
        self.power = power
        self.state = state
    }

    var effectiveState: OrbVisualState {
        state ?? (active ? .listening : .idle)
    }

    var body: some View {
        let resolved = effectiveState
        let clampedPower = min(1.0, max(0.0, power))
        let light = resolved == .listening ? clampedPower : 0.0
        let coreDiameter = size * 0.84

        ZStack {
            // Isolated from power/breath updates so macOS 26 Liquid Glass backdrop
            // never re-diffs on audio-level ticks.
            OrbGlassBackdrop(diameter: coreDiameter, opaque: opaque)
                .equatable()

            FlowFrame(
                size: size,
                active: resolved != .idle,
                light: light,
                opaque: opaque,
                state: resolved,
                reduceMotion: reduceMotion
            )
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

private struct OrbGlassBackdrop: View, Equatable {
    let diameter: CGFloat
    let opaque: Bool

    var body: some View {
        if #available(macOS 26.0, *), !opaque {
            // Reduce the apparent blur radius so the backdrop remains crisp
            // even at the floating panel's 48 pt diameter.
            let scale: CGFloat = 8
            Color.clear
                .frame(width: diameter * scale, height: diameter * scale)
                .glassEffect(.clear, in: Circle())
                .scaleEffect(1 / scale)
                .frame(width: diameter, height: diameter)
                .allowsHitTesting(false)
        }
    }
}

struct FlowFrame: View {
    let size: CGFloat
    let active: Bool
    let light: Double
    let opaque: Bool
    let state: OrbVisualState?
    private let reduceMotion: Bool

    init(
        size: CGFloat,
        active: Bool,
        light: Double,
        opaque: Bool,
        state: OrbVisualState? = nil
    ) {
        self.size = size
        self.active = active
        self.light = light
        self.opaque = opaque
        self.state = state
        self.reduceMotion = false
    }

    fileprivate init(
        size: CGFloat,
        active: Bool,
        light: Double,
        opaque: Bool,
        state: OrbVisualState?,
        reduceMotion: Bool
    ) {
        self.size = size
        self.active = active
        self.light = light
        self.opaque = opaque
        self.state = state
        self.reduceMotion = reduceMotion
    }

    private var resolvedState: OrbVisualState {
        state ?? (active ? .listening : .idle)
    }

    var body: some View {
        let resolved = resolvedState
        let clampedPower = min(1.0, max(0.0, light))
        let breath = pow(clampedPower, 0.78)
        let coreDiameter = size * 0.84
        let animateContinuously = !reduceMotion && (resolved == .thinking || resolved == .acting || resolved == .attention)
        let listeningBreath = resolved == .listening ? breath : 0.0

        ZStack {
            // MARK: 1. Outer ambient aura & state rings (strictly within size)
            outerAuraLayer(resolved: resolved, breath: breath, animate: animateContinuously)

            // MARK: 2. Core fluid glass sphere (zero per-tick blur passes)
            ZStack {
                // Base translucent glass body (static per state)
                Circle()
                    .fill(baseSphereGradient(for: resolved, opaque: opaque))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: resolved)

                // State-specific fluid interior
                innerFluidLayer(resolved: resolved, breath: breath, animate: animateContinuously)

                // Soft lower-edge refractive caustic (static per state + GPU-faded voice boost)
                Circle()
                    .fill(lowerCausticGradient(for: resolved))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: resolved)

                if resolved == .listening {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color(red: 0.46, green: 0.92, blue: 1.0).opacity(0.44),
                                    .clear
                                ],
                                center: UnitPoint(x: 0.58, y: 0.86),
                                startRadius: 0,
                                endRadius: size * 0.38
                            )
                        )
                        .opacity(listeningBreath)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: listeningBreath)
                        .allowsHitTesting(false)
                }

                // Pre-softened spherical inner bevel shadow (zero Gaussian blur pass)
                Circle()
                    .fill(innerBevelShadowGradient(opaque: opaque))
                    .allowsHitTesting(false)

                // Pre-softened top specular crescent (zero Gaussian blur pass)
                OrbTopSpecular(
                    coreDiameter: coreDiameter,
                    resolved: resolved,
                    listeningBreath: listeningBreath,
                    reduceMotion: reduceMotion
                )

                // Center Groudig cursor emblem (static per state + GPU-faded voice boost)
                OrbGlyphView(diameter: coreDiameter, state: resolved)
                    .equatable()

                if resolved == .listening {
                    OrbListeningGlyphBoost(diameter: coreDiameter)
                        .equatable()
                        .opacity(listeningBreath)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: listeningBreath)
                }

                // Crisp hairline glass perimeter rim (static per state + GPU-faded voice boost)
                Circle()
                    .strokeBorder(rimHighlightGradient(for: resolved), lineWidth: max(0.75, size * 0.018))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: resolved)

                if resolved == .listening {
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.90, green: 0.99, blue: 1.0).opacity(0.86),
                                    Color.white.opacity(0.18),
                                    Color(red: 0.24, green: 0.84, blue: 1.0).opacity(0.74)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: max(0.85, size * 0.020)
                        )
                        .opacity(listeningBreath)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: listeningBreath)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: coreDiameter, height: coreDiameter)
            .clipShape(Circle())
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    // MARK: - Outer Aura & Ring Layers

    @ViewBuilder
    private func outerAuraLayer(resolved: OrbVisualState, breath: Double, animate: Bool) -> some View {
        switch resolved {
        case .idle:
            // Zero continuous animation; subtle grounding shadow halo inside bounds.
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.34, green: 0.44, blue: 0.58).opacity(opaque ? 0.0 : 0.10),
                            .clear
                        ],
                        center: .center,
                        startRadius: size * 0.38,
                        endRadius: size * 0.49
                    )
                )
                .allowsHitTesting(false)

        case .listening:
            ListeningAuraLayer(size: size, breath: breath, reduceMotion: reduceMotion)

        case .thinking:
            if animate {
                ThinkingRimHalo(size: size)
            } else {
                ThinkingStaticRimHalo(size: size)
            }

        case .acting:
            if animate {
                ActingDoublePulse(size: size)
            } else {
                ActingStaticDoubleRing(size: size)
            }

        case .attention:
            if animate {
                AttentionBreathHalo(size: size)
            } else {
                AttentionStaticHalo(size: size)
            }
        }
    }

    // MARK: - Inner Fluid Layers

    @ViewBuilder
    private func innerFluidLayer(resolved: OrbVisualState, breath: Double, animate: Bool) -> some View {
        let coreDiameter = size * 0.84
        switch resolved {
        case .idle:
            // Subtle cool obsidian-slate inner depth.
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.32, green: 0.42, blue: 0.56).opacity(0.24),
                            Color(red: 0.14, green: 0.19, blue: 0.28).opacity(0.10),
                            .clear
                        ],
                        center: UnitPoint(x: 0.36, y: 0.30),
                        startRadius: 0,
                        endRadius: coreDiameter * 0.52
                    )
                )

        case .listening:
            ListeningFluidCore(diameter: coreDiameter, breath: breath, reduceMotion: reduceMotion)

        case .thinking:
            if animate {
                ThinkingInnerSwirl(diameter: coreDiameter)
            } else {
                ThinkingStaticSwirl(diameter: coreDiameter)
            }

        case .acting:
            if animate {
                ActingFocusedCore(diameter: coreDiameter)
            } else {
                ActingStaticCore(diameter: coreDiameter)
            }

        case .attention:
            if animate {
                AttentionInnerGlow(diameter: coreDiameter)
            } else {
                AttentionStaticInnerGlow(diameter: coreDiameter)
            }
        }
    }

    // MARK: - Static Per-State Gradients & Bevel Optics

    private func baseSphereGradient(for state: OrbVisualState, opaque: Bool) -> RadialGradient {
        let alpha: Double = opaque ? 1.0 : 0.84
        let colors: [Color]
        switch state {
        case .idle:
            colors = [
                Color(red: 0.20, green: 0.25, blue: 0.33).opacity(opaque ? 1.0 : 0.68),
                Color(red: 0.09, green: 0.12, blue: 0.18).opacity(opaque ? 1.0 : 0.80),
                Color(red: 0.04, green: 0.06, blue: 0.10).opacity(opaque ? 1.0 : 0.90)
            ]
        case .listening:
            colors = [
                Color(red: 0.10, green: 0.48, blue: 0.76).opacity(alpha),
                Color(red: 0.04, green: 0.24, blue: 0.48).opacity(opaque ? 1.0 : 0.88),
                Color(red: 0.02, green: 0.12, blue: 0.28).opacity(opaque ? 1.0 : 0.93)
            ]
        case .thinking:
            colors = [
                Color(red: 0.16, green: 0.22, blue: 0.46).opacity(alpha),
                Color(red: 0.09, green: 0.11, blue: 0.28).opacity(opaque ? 1.0 : 0.88),
                Color(red: 0.05, green: 0.06, blue: 0.18).opacity(opaque ? 1.0 : 0.94)
            ]
        case .acting:
            colors = [
                Color(red: 0.10, green: 0.42, blue: 0.92).opacity(opaque ? 1.0 : 0.88),
                Color(red: 0.04, green: 0.22, blue: 0.62).opacity(opaque ? 1.0 : 0.92),
                Color(red: 0.02, green: 0.10, blue: 0.34).opacity(opaque ? 1.0 : 0.95)
            ]
        case .attention:
            colors = [
                Color(red: 0.38, green: 0.20, blue: 0.11).opacity(alpha),
                Color(red: 0.22, green: 0.11, blue: 0.07).opacity(opaque ? 1.0 : 0.88),
                Color(red: 0.11, green: 0.06, blue: 0.05).opacity(opaque ? 1.0 : 0.94)
            ]
        }
        return RadialGradient(
            colors: colors,
            center: UnitPoint(x: 0.42, y: 0.32),
            startRadius: 0,
            endRadius: size * 0.46
        )
    }

    private func lowerCausticGradient(for state: OrbVisualState) -> RadialGradient {
        let tint: Color
        switch state {
        case .idle:
            tint = Color(red: 0.56, green: 0.68, blue: 0.84).opacity(0.20)
        case .listening:
            tint = Color(red: 0.42, green: 0.90, blue: 1.0).opacity(0.30)
        case .thinking:
            tint = Color(red: 0.62, green: 0.54, blue: 1.0).opacity(0.34)
        case .acting:
            tint = Color(red: 0.44, green: 0.82, blue: 1.0).opacity(0.46)
        case .attention:
            tint = Color(red: 1.0, green: 0.58, blue: 0.28).opacity(0.42)
        }
        return RadialGradient(
            colors: [tint, .clear],
            center: UnitPoint(x: 0.58, y: 0.86),
            startRadius: 0,
            endRadius: size * 0.36
        )
    }

    private func innerBevelShadowGradient(opaque: Bool) -> RadialGradient {
        let midAlpha = opaque ? 0.16 : 0.11
        let edgeAlpha = opaque ? 0.38 : 0.28
        return RadialGradient(
            gradient: Gradient(stops: [
                .init(color: .clear, location: 0.72),
                .init(color: Color.black.opacity(midAlpha), location: 0.90),
                .init(color: Color.black.opacity(edgeAlpha), location: 1.0)
            ]),
            center: .center,
            startRadius: 0,
            endRadius: size * 0.42
        )
    }

    private func rimHighlightGradient(for state: OrbVisualState) -> LinearGradient {
        let top: Color
        let bottom: Color
        switch state {
        case .idle:
            top = Color.white.opacity(0.44)
            bottom = Color(red: 0.58, green: 0.70, blue: 0.86).opacity(0.16)
        case .listening:
            top = Color(red: 0.82, green: 0.96, blue: 1.0).opacity(0.56)
            bottom = Color(red: 0.18, green: 0.78, blue: 1.0).opacity(0.36)
        case .thinking:
            top = Color(red: 0.86, green: 0.90, blue: 1.0).opacity(0.62)
            bottom = Color(red: 0.66, green: 0.48, blue: 1.0).opacity(0.42)
        case .acting:
            top = Color(red: 0.86, green: 0.96, blue: 1.0).opacity(0.84)
            bottom = Color(red: 0.22, green: 0.66, blue: 1.0).opacity(0.58)
        case .attention:
            top = Color(red: 1.0, green: 0.88, blue: 0.68).opacity(0.72)
            bottom = Color(red: 0.98, green: 0.44, blue: 0.34).opacity(0.52)
        }
        return LinearGradient(
            colors: [top, Color.white.opacity(0.08), bottom],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

// MARK: - Pre-Softened Top Specular Dome (Zero Blur Passes, GPU-Faded Voice Boost)

private struct OrbTopSpecular: View {
    let coreDiameter: CGFloat
    let resolved: OrbVisualState
    let listeningBreath: Double
    let reduceMotion: Bool

    private var baseOpacity: Double {
        switch resolved {
        case .idle: return 0.76
        case .listening: return 0.80
        case .thinking: return 0.86
        case .acting: return 0.96
        case .attention: return 0.84
        }
    }

    var body: some View {
        ZStack {
            // Static pre-softened specular crescent + upper-left glint
            OrbSpecularArtwork(coreDiameter: coreDiameter)
                .equatable()
                .opacity(baseOpacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: resolved)

            // GPU-interpolated extra specular gleam while speaking
            if resolved == .listening {
                OrbSpecularArtwork(coreDiameter: coreDiameter)
                    .equatable()
                    .opacity(0.32 * listeningBreath)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: listeningBreath)
            }
        }
        .allowsHitTesting(false)
    }
}

private struct OrbSpecularArtwork: View, Equatable {
    let coreDiameter: CGFloat

    var body: some View {
        ZStack {
            // Soft dome crescent sheen via pre-feathered radial gradient (no .blur)
            Ellipse()
                .fill(
                    RadialGradient(
                        gradient: Gradient(stops: [
                            .init(color: Color.white.opacity(0.56), location: 0.0),
                            .init(color: Color.white.opacity(0.28), location: 0.42),
                            .init(color: Color.white.opacity(0.07), location: 0.76),
                            .init(color: .clear, location: 1.0)
                        ]),
                        center: UnitPoint(x: 0.5, y: 0.24),
                        startRadius: 0,
                        endRadius: coreDiameter * 0.37
                    )
                )
                .frame(width: coreDiameter * 0.74, height: coreDiameter * 0.36)
                .offset(y: -coreDiameter * 0.24)

            // Crisp pre-feathered top-left specular glint arc (no .blur)
            Ellipse()
                .fill(
                    RadialGradient(
                        gradient: Gradient(stops: [
                            .init(color: Color.white.opacity(0.66), location: 0.0),
                            .init(color: Color.white.opacity(0.24), location: 0.55),
                            .init(color: .clear, location: 1.0)
                        ]),
                        center: .center,
                        startRadius: 0,
                        endRadius: coreDiameter * 0.16
                    )
                )
                .frame(width: coreDiameter * 0.32, height: coreDiameter * 0.11)
                .rotationEffect(.degrees(-22))
                .offset(x: -coreDiameter * 0.14, y: -coreDiameter * 0.31)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Listening State Layers (100% GPU-Interpolated Opacity & Scale)

private struct ListeningAuraLayer: View {
    let size: CGFloat
    let breath: Double
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            // Constant ambient baseline glow while listening
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.18, green: 0.80, blue: 1.0).opacity(0.24),
                            Color(red: 0.08, green: 0.56, blue: 0.98).opacity(0.12),
                            .clear
                        ],
                        center: .center,
                        startRadius: size * 0.34,
                        endRadius: size * 0.50
                    )
                )

            // Constant peak aura modulated solely via GPU opacity & scale
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.22, green: 0.84, blue: 1.0).opacity(0.56),
                            Color(red: 0.08, green: 0.58, blue: 1.0).opacity(0.28),
                            .clear
                        ],
                        center: .center,
                        startRadius: size * 0.34,
                        endRadius: size * 0.50
                    )
                )
                .scaleEffect(0.92 + 0.08 * breath)
                .opacity(breath)

            // Primary reactive wave ring (constant gradient, lineWidth, and frame)
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color(red: 0.62, green: 0.94, blue: 1.0),
                            Color(red: 0.12, green: 0.70, blue: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: max(1.3, size * 0.036)
                )
                .frame(width: size * 0.95, height: size * 0.95)
                .scaleEffect(0.89 + 0.11 * breath)
                .opacity(0.32 + 0.64 * breath)

            // Secondary harmonic outer whisper ring (constant stroke and frame)
            Circle()
                .strokeBorder(
                    Color(red: 0.52, green: 0.90, blue: 1.0),
                    lineWidth: max(0.9, size * 0.016)
                )
                .frame(width: size * 0.97, height: size * 0.97)
                .scaleEffect(0.88 + 0.12 * breath)
                .opacity(0.46 * breath)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: breath)
        .allowsHitTesting(false)
    }
}

private struct ListeningFluidCore: View {
    let diameter: CGFloat
    let breath: Double
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            // Constant calm cyan fluid base
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.44, green: 0.90, blue: 1.0).opacity(0.46),
                            Color(red: 0.12, green: 0.70, blue: 1.0).opacity(0.30),
                            .clear
                        ],
                        center: UnitPoint(x: 0.50, y: 0.54),
                        startRadius: 0,
                        endRadius: diameter * 0.46
                    )
                )

            // Constant luminous peak fluid bloom scaled & faded purely on GPU
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.68, green: 0.96, blue: 1.0).opacity(0.84),
                            Color(red: 0.16, green: 0.76, blue: 1.0).opacity(0.58),
                            .clear
                        ],
                        center: UnitPoint(x: 0.50, y: 0.54),
                        startRadius: 0,
                        endRadius: diameter * 0.54
                    )
                )
                .scaleEffect(0.82 + 0.24 * breath)
                .opacity(breath)

            // Constant upper-cyan liquid shimmer lobe modulated purely on GPU
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.42, green: 0.90, blue: 1.0).opacity(0.52),
                            .clear
                        ],
                        center: UnitPoint(x: 0.32, y: 0.34),
                        startRadius: 0,
                        endRadius: diameter * 0.44
                    )
                )
                .scaleEffect(0.90 + 0.14 * breath)
                .opacity(0.36 + 0.64 * breath)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: breath)
        .allowsHitTesting(false)
    }
}

// MARK: - Thinking State Layers (Iridescent Rotating Halo + Inner Swirl)

private enum IridescentPalette {
    static let rimColors: [Color] = [
        Color(red: 0.22, green: 0.84, blue: 1.0),
        Color(red: 0.36, green: 0.46, blue: 0.98),
        Color(red: 0.68, green: 0.36, blue: 0.98),
        Color(red: 0.80, green: 0.62, blue: 1.0),
        Color(red: 0.42, green: 0.92, blue: 1.0),
        Color(red: 0.22, green: 0.84, blue: 1.0)
    ]
}

private final class OrbAnimFlag: ObservableObject {
    @Published var active = false
}

private final class OrbDualSpinFlag: ObservableObject {
    @Published var primary = false
    @Published var secondary = false
}

private final class OrbDelayFlag: ObservableObject {
    @Published var ready: Bool
    init(ready: Bool) { self.ready = ready }
}

private struct ThinkingRimHalo: View {
    let size: CGFloat
    @StateObject private var anim = OrbAnimFlag()

    var body: some View {
        ZStack {
            // Subtle ambient violet-cyan outer sheen
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.44, green: 0.56, blue: 1.0).opacity(0.26),
                            Color(red: 0.62, green: 0.38, blue: 0.98).opacity(0.12),
                            .clear
                        ],
                        center: .center,
                        startRadius: size * 0.36,
                        endRadius: size * 0.50
                    )
                )

            // Soft feathered rotating halo bloom
            Circle()
                .strokeBorder(
                    AngularGradient(colors: IridescentPalette.rimColors, center: .center),
                    lineWidth: max(2.2, size * 0.068)
                )
                .frame(width: size * 0.90, height: size * 0.90)
                .blur(radius: size * 0.024)
                .opacity(0.58)
                .rotationEffect(.degrees(anim.active ? 360 : 0))

            // Crisp rotating iridescent angular shimmer rim
            Circle()
                .strokeBorder(
                    AngularGradient(colors: IridescentPalette.rimColors, center: .center),
                    lineWidth: max(1.5, size * 0.040)
                )
                .frame(width: size * 0.91, height: size * 0.91)
                .rotationEffect(.degrees(anim.active ? 360 : 0))
        }
        .onAppear {
            withAnimation(.linear(duration: 2.2).repeatForever(autoreverses: false)) {
                anim.active = true
            }
        }
        .allowsHitTesting(false)
    }
}

private struct ThinkingStaticRimHalo: View {
    let size: CGFloat

    var body: some View {
        Circle()
            .strokeBorder(
                AngularGradient(colors: IridescentPalette.rimColors, center: .center),
                lineWidth: max(1.5, size * 0.040)
            )
            .frame(width: size * 0.91, height: size * 0.91)
            .allowsHitTesting(false)
    }
}

private struct ThinkingInnerSwirl: View {
    let diameter: CGFloat
    @StateObject private var anim = OrbDualSpinFlag()

    var body: some View {
        ZStack {
            // Cyan-aqua fluid plume drifting gently
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.24, green: 0.86, blue: 1.0).opacity(0.58),
                            Color(red: 0.16, green: 0.56, blue: 0.98).opacity(0.20),
                            .clear
                        ],
                        center: UnitPoint(x: 0.30, y: 0.34),
                        startRadius: 0,
                        endRadius: diameter * 0.50
                    )
                )
                .rotationEffect(.degrees(anim.primary ? 360 : 0))

            // Indigo-violet counter-drifting plume
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.68, green: 0.38, blue: 1.0).opacity(0.56),
                            Color(red: 0.38, green: 0.40, blue: 0.96).opacity(0.22),
                            .clear
                        ],
                        center: UnitPoint(x: 0.72, y: 0.68),
                        startRadius: 0,
                        endRadius: diameter * 0.50
                    )
                )
                .rotationEffect(.degrees(anim.secondary ? -360 : 0))

            // Soft rotating angular chromatic sheen
            Circle()
                .fill(
                    AngularGradient(
                        colors: [
                            Color(red: 0.34, green: 0.88, blue: 1.0).opacity(0.18),
                            .clear,
                            Color(red: 0.68, green: 0.44, blue: 1.0).opacity(0.20),
                            .clear,
                            Color(red: 0.34, green: 0.88, blue: 1.0).opacity(0.18)
                        ],
                        center: .center
                    )
                )
                .blur(radius: diameter * 0.06)
                .rotationEffect(.degrees(anim.primary ? 360 : 0))
        }
        .onAppear {
            withAnimation(.linear(duration: 3.6).repeatForever(autoreverses: false)) {
                anim.primary = true
            }
            withAnimation(.linear(duration: 5.0).repeatForever(autoreverses: false)) {
                anim.secondary = true
            }
        }
        .allowsHitTesting(false)
    }
}

private struct ThinkingStaticSwirl: View {
    let diameter: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color(red: 0.24, green: 0.86, blue: 1.0).opacity(0.48), .clear],
                        center: UnitPoint(x: 0.30, y: 0.34),
                        startRadius: 0,
                        endRadius: diameter * 0.48
                    )
                )
            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color(red: 0.68, green: 0.38, blue: 1.0).opacity(0.46), .clear],
                        center: UnitPoint(x: 0.72, y: 0.68),
                        startRadius: 0,
                        endRadius: diameter * 0.48
                    )
                )
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Acting State Layers (Electric-Blue Double Pulse Ring + Focused Core)

private struct ActingDoublePulse: View {
    let size: CGFloat
    private let period: Double = 1.30

    var body: some View {
        ZStack {
            // Crisp electric-blue ambient glow inside size
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.14, green: 0.58, blue: 1.0).opacity(0.40),
                            Color(red: 0.08, green: 0.38, blue: 0.96).opacity(0.16),
                            .clear
                        ],
                        center: .center,
                        startRadius: size * 0.34,
                        endRadius: size * 0.50
                    )
                )

            ActingPulseRing(size: size, delay: 0.0, period: period)
            ActingPulseRing(size: size, delay: period * 0.5, period: period)
        }
        .allowsHitTesting(false)
    }
}

private struct ActingPulseRing: View {
    let size: CGFloat
    let delay: Double
    let period: Double
    @StateObject private var gate: OrbDelayFlag

    init(size: CGFloat, delay: Double, period: Double) {
        self.size = size
        self.delay = delay
        self.period = period
        _gate = StateObject(wrappedValue: OrbDelayFlag(ready: delay <= 0))
    }

    var body: some View {
        Group {
            if gate.ready {
                ActingPulseWave(size: size, period: period)
            }
        }
        .task {
            guard !gate.ready else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            gate.ready = true
        }
    }
}

private struct ActingPulseWave: View {
    let size: CGFloat
    let period: Double
    @StateObject private var anim = OrbAnimFlag()

    var body: some View {
        Circle()
            .strokeBorder(
                LinearGradient(
                    colors: [
                        Color(red: 0.54, green: 0.90, blue: 1.0),
                        Color(red: 0.14, green: 0.52, blue: 1.0)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: max(1.2, size * 0.032)
            )
            .frame(width: size * 0.97, height: size * 0.97)
            .scaleEffect(anim.active ? 1.0 : 0.80)
            .opacity(anim.active ? 0.0 : 0.94)
            .onAppear {
                withAnimation(.easeOut(duration: period).repeatForever(autoreverses: false)) {
                    anim.active = true
                }
            }
            .allowsHitTesting(false)
    }
}

private struct ActingStaticDoubleRing: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(Color(red: 0.24, green: 0.68, blue: 1.0).opacity(0.82), lineWidth: max(1.2, size * 0.028))
                .frame(width: size * 0.89, height: size * 0.89)
            Circle()
                .strokeBorder(Color(red: 0.44, green: 0.84, blue: 1.0).opacity(0.40), lineWidth: max(1.0, size * 0.020))
                .frame(width: size * 0.96, height: size * 0.96)
        }
        .allowsHitTesting(false)
    }
}

private struct ActingFocusedCore: View {
    let diameter: CGFloat
    @StateObject private var anim = OrbAnimFlag()

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.78, green: 0.96, blue: 1.0).opacity(0.86),
                            Color(red: 0.18, green: 0.60, blue: 1.0).opacity(0.62),
                            Color(red: 0.06, green: 0.30, blue: 0.88).opacity(0.24),
                            .clear
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: diameter * 0.48
                    )
                )
                .scaleEffect(anim.active ? 1.05 : 0.92)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                anim.active = true
            }
        }
        .allowsHitTesting(false)
    }
}

private struct ActingStaticCore: View {
    let diameter: CGFloat

    var body: some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [
                        Color(red: 0.78, green: 0.96, blue: 1.0).opacity(0.80),
                        Color(red: 0.18, green: 0.60, blue: 1.0).opacity(0.56),
                        .clear
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: diameter * 0.46
                )
            )
            .allowsHitTesting(false)
    }
}

// MARK: - Attention State Layers (Warm Amber-Coral Breathing Rim + Soft Glow)

private enum AttentionPalette {
    static let rimGradient = LinearGradient(
        colors: [
            Color(red: 1.0, green: 0.78, blue: 0.30),
            Color(red: 0.99, green: 0.52, blue: 0.22),
            Color(red: 0.97, green: 0.38, blue: 0.38)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

private struct AttentionBreathHalo: View {
    let size: CGFloat
    @StateObject private var anim = OrbAnimFlag()

    var body: some View {
        ZStack {
            // Soft warm ambient glow breathing cleanly inside size (GPU opacity only)
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 1.0, green: 0.60, blue: 0.24).opacity(0.46),
                            Color(red: 0.98, green: 0.40, blue: 0.34).opacity(0.22),
                            .clear
                        ],
                        center: .center,
                        startRadius: size * 0.34,
                        endRadius: size * 0.50
                    )
                )
                .opacity(anim.active ? 1.0 : 0.42)

            // Feathered warm rim bloom
            Circle()
                .strokeBorder(AttentionPalette.rimGradient, lineWidth: max(2.2, size * 0.068))
                .frame(width: size * 0.89, height: size * 0.89)
                .blur(radius: size * 0.024)
                .scaleEffect(anim.active ? 1.025 : 0.975)
                .opacity(anim.active ? 0.74 : 0.32)

            // Crisp amber-coral breathing rim
            Circle()
                .strokeBorder(AttentionPalette.rimGradient, lineWidth: max(1.6, size * 0.042))
                .frame(width: size * 0.90, height: size * 0.90)
                .scaleEffect(anim.active ? 1.02 : 0.98)
                .opacity(anim.active ? 1.0 : 0.56)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: true)) {
                anim.active = true
            }
        }
        .allowsHitTesting(false)
    }
}

private struct AttentionStaticHalo: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 1.0, green: 0.60, blue: 0.24).opacity(0.34),
                            .clear
                        ],
                        center: .center,
                        startRadius: size * 0.34,
                        endRadius: size * 0.50
                    )
                )

            Circle()
                .strokeBorder(AttentionPalette.rimGradient, lineWidth: max(1.6, size * 0.042))
                .frame(width: size * 0.90, height: size * 0.90)
        }
        .allowsHitTesting(false)
    }
}

private struct AttentionInnerGlow: View {
    let diameter: CGFloat
    @StateObject private var anim = OrbAnimFlag()

    var body: some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [
                        Color(red: 1.0, green: 0.72, blue: 0.34).opacity(0.56),
                        Color(red: 0.98, green: 0.42, blue: 0.32).opacity(0.34),
                        .clear
                    ],
                    center: UnitPoint(x: 0.50, y: 0.56),
                    startRadius: 0,
                    endRadius: diameter * 0.48
                )
            )
            .opacity(anim.active ? 1.0 : 0.48)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: true)) {
                    anim.active = true
                }
            }
            .allowsHitTesting(false)
    }
}

private struct AttentionStaticInnerGlow: View {
    let diameter: CGFloat

    var body: some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [
                        Color(red: 1.0, green: 0.72, blue: 0.34).opacity(0.42),
                        Color(red: 0.98, green: 0.42, blue: 0.32).opacity(0.24),
                        .clear
                    ],
                    center: UnitPoint(x: 0.50, y: 0.56),
                    startRadius: 0,
                    endRadius: diameter * 0.48
                )
            )
            .allowsHitTesting(false)
    }
}

// MARK: - Embedded Cursor Glyph Emblem (Static Per-State + GPU-Faded Voice Boost)

private struct OrbGlyphView: View, Equatable {
    let diameter: CGFloat
    let state: OrbVisualState

    var body: some View {
        Canvas { ctx, _ in
            let s = diameter / 110.0
            ctx.scaleBy(x: s, y: s)
            let mark = CursorGlyph.path
            ctx.fill(
                mark,
                with: .linearGradient(
                    Gradient(colors: fillColors),
                    startPoint: CGPoint(x: 40, y: 34),
                    endPoint: CGPoint(x: 56, y: 70)
                )
            )
            ctx.stroke(mark, with: .color(strokeColor), lineWidth: 1.0)
            ctx.clip(to: mark)
            ctx.fill(
                mark,
                with: .radialGradient(
                    Gradient(colors: [.white.opacity(0.32), .clear]),
                    center: CGPoint(x: 47, y: 36),
                    startRadius: 0,
                    endRadius: 11
                )
            )
        }
        .frame(width: diameter, height: diameter)
        .allowsHitTesting(false)
    }

    private var fillColors: [Color] {
        switch state {
        case .idle:
            return [
                Color(red: 0.78, green: 0.85, blue: 0.94).opacity(0.56),
                Color(red: 0.38, green: 0.48, blue: 0.62).opacity(0.62)
            ]
        case .listening:
            return [
                Color(red: 0.86, green: 0.96, blue: 1.0).opacity(0.80),
                Color(red: 0.44, green: 0.84, blue: 1.0).opacity(0.76)
            ]
        case .thinking:
            return [
                Color(red: 0.92, green: 0.94, blue: 1.0).opacity(0.86),
                Color(red: 0.64, green: 0.68, blue: 0.98).opacity(0.80)
            ]
        case .acting:
            return [
                Color.white.opacity(0.96),
                Color(red: 0.68, green: 0.92, blue: 1.0).opacity(0.92)
            ]
        case .attention:
            return [
                Color(red: 1.0, green: 0.94, blue: 0.82).opacity(0.92),
                Color(red: 0.98, green: 0.68, blue: 0.44).opacity(0.84)
            ]
        }
    }

    private var strokeColor: Color {
        switch state {
        case .idle:
            return Color.white.opacity(0.32)
        case .listening:
            return Color.white.opacity(0.54)
        case .thinking:
            return Color(red: 0.88, green: 0.92, blue: 1.0).opacity(0.62)
        case .acting:
            return Color.white.opacity(0.84)
        case .attention:
            return Color(red: 1.0, green: 0.88, blue: 0.66).opacity(0.72)
        }
    }
}

private struct OrbListeningGlyphBoost: View, Equatable {
    let diameter: CGFloat

    var body: some View {
        Canvas { ctx, _ in
            let s = diameter / 110.0
            ctx.scaleBy(x: s, y: s)
            let mark = CursorGlyph.path
            ctx.fill(
                mark,
                with: .linearGradient(
                    Gradient(colors: [
                        Color.white.opacity(0.96),
                        Color(red: 0.72, green: 0.96, blue: 1.0).opacity(0.90)
                    ]),
                    startPoint: CGPoint(x: 40, y: 34),
                    endPoint: CGPoint(x: 56, y: 70)
                )
            )
            ctx.stroke(mark, with: .color(Color.white.opacity(0.90)), lineWidth: 1.1)
        }
        .frame(width: diameter, height: diameter)
        .allowsHitTesting(false)
    }
}

// Shared 110-point artwork. The rounded upper-left tip is the click anchor.
enum CursorGlyph {
    static let path: Path = {
        var mark = Path()
        mark.move(to: CGPoint(x: 38, y: 47))
        mark.addCurve(to: CGPoint(x: 49, y: 35), control1: CGPoint(x: 35, y: 38), control2: CGPoint(x: 40, y: 32))
        mark.addLine(to: CGPoint(x: 70, y: 43))
        mark.addCurve(to: CGPoint(x: 72, y: 57), control1: CGPoint(x: 79, y: 46), control2: CGPoint(x: 80, y: 53))
        mark.addCurve(to: CGPoint(x: 58, y: 71), control1: CGPoint(x: 64, y: 60), control2: CGPoint(x: 61, y: 62))
        mark.addCurve(to: CGPoint(x: 43, y: 67), control1: CGPoint(x: 55, y: 79), control2: CGPoint(x: 45, y: 77))
        mark.closeSubpath()
        return mark
    }()

    static let pointer = path.applying(
        CGAffineTransform(translationX: 6, y: 6)
            .scaledBy(x: 0.54, y: 0.54)
            .translatedBy(x: -39, y: -36)
    )
}
