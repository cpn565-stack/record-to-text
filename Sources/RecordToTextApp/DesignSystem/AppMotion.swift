import SwiftUI

/// Centralized motion tokens and accessibility-safe animation primitives (macOS 14+).
enum AppMotion {
    /// Observable transition disposition chosen by `AppMotion.transition(_:reduceMotion:)`.
    enum TransitionDisposition: Equatable {
        case opacityOnly
        case spatial
    }

    /// Fast, crisp micro-interaction spring (hover reveals, pill switches, copy feedback, numeric ticks).
    static let snappy: Animation = .snappy(duration: 0.22, extraBounce: 0.0)

    /// High-damping, zero-overshoot layout spring (height morphs, cross-section card moves, accordions, action bar).
    static let layout: Animation = .spring(duration: 0.32, bounce: 0.0)

    /// Subtle tactile bounce reserved strictly for physical arrival events (file drop target, job completion highlight).
    static let celebrate: Animation = .spring(duration: 0.38, bounce: 0.20)

    /// Smooth fade-out curve for transient completion highlights.
    static let highlightSettle: Animation = .smooth(duration: 0.50, extraBounce: 0.0)

    /// Continuous linear interpolation bridging 0.35s periodic progress ticks without stepping.
    static let progressGlide: Animation = .linear(duration: 0.38)

    /// Micro-press spring for custom plain-styled interactive pills and cards.
    static let press: Animation = .snappy(duration: 0.14, extraBounce: 0.0)

    /// Returns `nil` when Reduce Motion is enabled so value-driven `.animation(_:value:)` becomes instant.
    static func resolved(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }

    /// Executes `updates` inside `withAnimation` only when Reduce Motion is disabled.
    static func perform(_ animation: Animation, reduceMotion: Bool, _ updates: () -> Void) {
        if reduceMotion {
            updates()
        } else {
            withAnimation(animation, updates)
        }
    }

    /// Tracks active nested `performWithoutAnimation` scopes on `MainActor` so tests can verify
    /// asynchronous disk callbacks execute synchronously inside the disabled-animation transaction.
    @MainActor private(set) static var withoutAnimationDepth: Int = 0

    /// Executes asynchronous disk/cache state writebacks with animations strictly disabled so
    /// initial mounts, scroll remounts, and file-status updates never trigger value animations.
    @MainActor
    static func performWithoutAnimation(_ updates: () -> Void) {
        withoutAnimationDepth += 1
        defer { withoutAnimationDepth -= 1 }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, updates)
    }

    /// Returns the formal transition disposition used by `transition(_:reduceMotion:)`.
    static func transitionDisposition(reduceMotion: Bool) -> TransitionDisposition {
        reduceMotion ? .opacityOnly : .spatial
    }

    /// Degrades spatial/blur transitions to pure `.opacity` when Reduce Motion is active.
    static func transition(_ transition: AnyTransition, reduceMotion: Bool) -> AnyTransition {
        switch transitionDisposition(reduceMotion: reduceMotion) {
        case .opacityOnly:
            return .opacity
        case .spatial:
            return transition
        }
    }
}

/// macOS 14-compatible equivalent of Blur-Crossfade (`opacity + gaussian blur + subtle scale + optional y-offset`).
struct AppBlurScaleModifier: ViewModifier, Equatable {
    let blurRadius: CGFloat
    let scale: CGFloat
    let opacity: Double
    let yOffset: CGFloat

    static let identity = AppBlurScaleModifier(blurRadius: 0, scale: 1, opacity: 1, yOffset: 0)

    static func active(
        radius: CGFloat = 5,
        scale: CGFloat = 0.975,
        yOffset: CGFloat = 0
    ) -> AppBlurScaleModifier {
        AppBlurScaleModifier(blurRadius: radius, scale: scale, opacity: 0, yOffset: yOffset)
    }

    func body(content: Content) -> some View {
        content
            .opacity(opacity)
            .blur(radius: blurRadius)
            .scaleEffect(scale)
            .offset(y: yOffset)
    }
}

extension AnyTransition {
    static func appBlurScale(
        radius: CGFloat = 5,
        scale: CGFloat = 0.975,
        yOffset: CGFloat = 0
    ) -> AnyTransition {
        .modifier(
            active: AppBlurScaleModifier.active(radius: radius, scale: scale, yOffset: yOffset),
            identity: AppBlurScaleModifier.identity
        )
    }
}

/// Subtle tactile press feedback for custom `.plain` capsule chips and selection cards.
/// Never apply to native AppKit `.bordered` / `.borderedProminent` buttons or `Menu` controls.
struct TactileSurfaceButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97
    var isLocked: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let shouldScale = configuration.isPressed && !isLocked && !reduceMotion
        configuration.label
            .scaleEffect(shouldScale ? pressedScale : 1.0)
            .animation(AppMotion.resolved(AppMotion.press, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// High-damping 2-cycle horizontal decay shake (~190ms) for explicit validation failures.
private struct ErrorShakeModifier: ViewModifier {
    let trigger: Int
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { view, xOffset in
                view.offset(x: xOffset)
            } keyframes: { _ in
                CubicKeyframe(-6, duration: 0.045)
                CubicKeyframe(5, duration: 0.045)
                CubicKeyframe(-3, duration: 0.045)
                CubicKeyframe(1.5, duration: 0.030)
                CubicKeyframe(0, duration: 0.025)
            }
        }
    }
}

extension View {
    func appErrorShake(trigger: Int, reduceMotion: Bool) -> some View {
        modifier(ErrorShakeModifier(trigger: trigger, reduceMotion: reduceMotion))
    }
}
