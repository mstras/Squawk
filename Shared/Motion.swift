import SwiftUI

/// Squawk's motion tokens. Every animation in the app comes from here so timings stay consistent,
/// and everything is skipped when the person has Reduce Motion turned on.
enum Motion {
    /// Talk button sinking in under your thumb: quick and firm.
    static let press = Animation.spring(response: 0.2, dampingFraction: 0.62)
    /// Talk button springing back when you let go: a touch of overshoot.
    static let release = Animation.spring(response: 0.42, dampingFraction: 0.5)
    /// Voice-level ring following the microphone: fast and smooth.
    static let level = Animation.interactiveSpring(response: 0.14, dampingFraction: 0.8)
    /// General state changes (colors, captions, now-playing).
    static let state = Animation.spring(response: 0.35, dampingFraction: 0.86)
    /// Things arriving (new messages, badges, banners): a little slower so the eye catches them.
    static let enter = Animation.spring(response: 0.45, dampingFraction: 0.8)
    /// Rolling numbers on unheard counts.
    static let count = Animation.spring(response: 0.32, dampingFraction: 0.72)
    /// Playback progress filling the waveform.
    static let progress = Animation.linear(duration: 0.12)
    /// The "didn't send" shake.
    static let shake = Animation.linear(duration: 0.42)

    /// Returns the animation, or nil when Reduce Motion is on.
    static func allowed(_ animation: Animation, reduce: Bool) -> Animation? { reduce ? nil : animation }
}

extension AnyTransition {
    /// Badges and dots: pop in, vanish quickly (asymmetric so leaving never lingers).
    static var pop: AnyTransition {
        .asymmetric(insertion: .scale(scale: 0.4).combined(with: .opacity),
                    removal: .opacity.animation(.easeOut(duration: 0.12)))
    }

    /// Banners and button rows: slide down into place, fade out when leaving.
    static var drop: AnyTransition {
        .asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                    removal: .opacity.animation(.easeOut(duration: 0.15)))
    }
}

/// Horizontal shake for errors; animate `shakes` up by 1 to play it once.
struct Shake: GeometryEffect {
    var shakes: CGFloat
    var distance: CGFloat = 7

    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        // Three decaying swings per shake.
        let progress = shakes - shakes.rounded(.down)
        let x = distance * sin(progress * .pi * 6) * (1 - progress)
        return ProjectionTransform(CGAffineTransform(translationX: x, y: 0))
    }
}

/// A soft highlight sweeping across a view, for "working on it" states (e.g. a message still sending).
struct Shimmer: ViewModifier {
    var active: Bool
    var cornerRadius: CGFloat = 16
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay {
            if active && !reduceMotion {
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .white.opacity(0.5), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.45)
                        .keyframeAnimator(initialValue: -0.5, repeating: true) { band, x in
                            band.offset(x: x * geo.size.width)
                        } keyframes: { _ in
                            LinearKeyframe(1.1, duration: 1.3)
                        }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
    }
}

extension View {
    func shimmer(_ active: Bool, cornerRadius: CGFloat = 16) -> some View {
        modifier(Shimmer(active: active, cornerRadius: cornerRadius))
    }

    /// Rolling-number transition for counts, animated unless Reduce Motion is on.
    func rollingNumber(_ value: Int, reduce: Bool) -> some View {
        contentTransition(.numericText(value: Double(value)))
            .animation(Motion.allowed(Motion.count, reduce: reduce), value: value)
    }
}
