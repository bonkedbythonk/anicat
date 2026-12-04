import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Motion kinds

/// The movements the app makes. Naming the *occasion* rather than a
/// curve is the point: a call site says what it is animating and this file
/// stays the only place that decides how, including whether it moves at all.
public enum SumiMotion: Sendable {
    /// Switching a sidebar section or a tab rail. Short, no overshoot.
    case tab
    /// Pushing or popping a whole page.
    case page
    /// A pill, badge or indicator settling into place.
    case pop
    /// A `matchedGeometryEffect` hand-off, the poster morph above all.
    case morph
    /// The same hand-off run backwards: a poster returning to the card it
    /// came from. Critically damped, where `morph` is not. A spring at 0.86
    /// damping overshoots its target and rings back -- lively on the way out
    /// of a card, and on the way back the owner described it as the page
    /// vibrating before it went into place. Arriving somewhere it already
    /// was does not want a bounce.
    case morphReturn
    /// Something new coming onto the screen: a section, an overlay, a row,
    /// a loaded poster, a line of text. A spring with a little settle at the
    /// end, which is what tells an arrival from a fade. Not `morph`: that one
    /// carries a thrown poster across the window and is tuned for travel.
    case arrive
}

// MARK: - Policy

/// Whether the system has asked for less movement and less transparency.
///
/// The flags are cached in plain storage and refreshed by a notification
/// observer rather than read live: `NSWorkspace.shared` is main-actor
/// isolated, and reading it from `Animation.sumi(_:)` would make every call
/// site main-actor too — including the ones inside `NSViewRepresentable`
/// coordinators and animation modifiers that are not.
public enum MotionPolicy {
    nonisolated(unsafe) private static var cachedReduceMotion = false
    nonisolated(unsafe) private static var cachedReduceTransparency = false

    /// True when the user has asked for reduced motion. Reading this starts
    /// the observer on first use, so nothing has to remember to call a setup
    /// function from the app's launch path.
    public static var reduce: Bool {
        _ = bootstrap
        return cachedReduceMotion
    }

    public static var reduceTransparency: Bool {
        _ = bootstrap
        return cachedReduceTransparency
    }

    private static let bootstrap: Void = {
        #if os(macOS)
        // The observer fires on the main queue and the first read is normally
        // from a view body, so take the launch value synchronously when we are
        // already on the main thread and let the observer fill it in otherwise.
        // A wrong `false` for one frame is a smoother animation, not a crash.
        if Thread.isMainThread {
            MainActor.assumeIsolated { refresh() }
        } else {
            Task { @MainActor in refresh() }
        }
        NotificationCenter.default.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { refresh() }
        }
        #elseif canImport(UIKit)
        // Same shape as the macOS branch: the first read hops to the main
        // actor rather than asserting it, since the bootstrap can run from
        // wherever the first `reduce` read happens.
        Task { @MainActor in
            cachedReduceMotion = UIAccessibility.isReduceMotionEnabled
            cachedReduceTransparency = UIAccessibility.isReduceTransparencyEnabled
        }
        NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            // The observer block is Sendable and the UIKit flags are
            // main-actor isolated; the queue is main, so the isolation is
            // asserted rather than hopped to, same as the macOS branch.
            MainActor.assumeIsolated { cachedReduceMotion = UIAccessibility.isReduceMotionEnabled }
        }
        NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { cachedReduceTransparency = UIAccessibility.isReduceTransparencyEnabled }
        }
        #endif
    }()

    #if os(macOS)
    @MainActor
    private static func refresh() {
        let workspace = NSWorkspace.shared
        cachedReduceMotion = workspace.accessibilityDisplayShouldReduceMotion
        cachedReduceTransparency = workspace.accessibilityDisplayShouldReduceTransparency
    }
    #endif

    /// The fade every animation collapses to under reduced motion. A duration
    /// rather than `nil`: dropping the animation entirely makes state changes
    /// snap, which reads as a glitch rather than as calm.
    public static let reducedFade: Animation = .easeInOut(duration: 0.2)

    /// A multiplier on every house curve: whatever `anicat_slow_motion` is
    /// set to, and 1 otherwise. It is here rather than in a branch
    /// somebody re-adds by hand each time because a 0.26s close cannot be
    /// judged by eye: five sessions in a row changed a curve, shipped it, and
    /// asked the owner whether it was better. Anything that times itself
    /// against a house curve has to scale with it (see
    /// `RootView.detailFadeOut`), or slow motion pulls the pair apart and
    /// shows a defect that does not exist at 1x.
    /// `defaults write com.anicat.app anicat_slow_motion 8` and relaunch; any
    /// value below 1 is ignored. `UserDefaults` rather than an environment
    /// variable because the app is normally started by Launch Services (the
    /// Dock, `open`, `dev-run.sh`), which does not forward one -- an
    /// `ANICAT_SLOW_MOTION=1 open -n Anicat.app` runs at full speed and looks
    /// like the transition is fine.
    public static let slowMotion: Double = {
        let factor = UserDefaults.standard.double(forKey: "anicat_slow_motion")
        return factor > 1 ? factor : 1
    }()
}

// MARK: - House curves

public extension Animation {
    /// The house curve for an occasion, already collapsed to a fade when the
    /// system has asked for reduced motion. Prefer this over naming
    /// `.snappy`/`.smooth`/`.spring` at a call site: those ignore the setting.
    ///
    /// It cannot cover `phaseAnimator`, `keyframeAnimator` or
    /// `scrollTransition`, which take an animation per phase, per track or a
    /// closure, and so never hand the policy one value to collapse. A phase animator added without its own reduced-motion
    /// path is an accessibility regression; hold it at a single phase — there
    /// is then nothing to advance to — rather than giving it a zero-duration
    /// curve, which still ticks.
    static func sumi(_ kind: SumiMotion) -> Animation {
        guard !MotionPolicy.reduce else { return MotionPolicy.reducedFade }
        let scale = MotionPolicy.slowMotion
        switch kind {
        case .tab:
            return .snappy(duration: 0.25 * scale, extraBounce: 0)
        case .page:
            return .smooth(duration: 0.35 * scale)
        case .pop:
            return .spring(response: 0.30 * scale, dampingFraction: 0.82)
        case .morph:
            return .spring(response: 0.38 * scale, dampingFraction: 0.86)
        case .arrive:
            return .spring(response: 0.42 * scale, dampingFraction: 0.8)
        case .morphReturn:
            // Deliberately shorter than `RootView.detailFadeOut` (0.26), not
            // equal to it. The poster travels inside the page that fade is
            // removing, and the card it is flying back to is fully opaque
            // underneath the whole time -- the feed is not pushed back during
            // a morph. Matched durations therefore spend the last third of
            // the travel at almost no opacity, over a card that is already
            // there, which reads as the poster skipping the end and the card
            // snapping into place.
            //
            // Landing first fixes it: the poster arrives while it can still
            // be seen, and the opacity it has left is spent cross-fading
            // into a card it is now exactly on top of, where fading is
            // invisible.
            //
            // What matters is the *ratio* to the fade, not this number: the
            // fade is an ease-in-out and spends itself in the middle, so
            // landing at 0.58 of it puts the poster down at roughly 0.38
            // opacity, where the arrival is legible. At 0.7 of it the poster
            // still arrived at about a fifth and it read as not arriving at
            // all. Change the pair together or the arrival goes back to
            // being invisible.
            return .smooth(duration: 0.19 * scale)
        }
    }
}

public extension View {
    /// Applies a transition, or a plain opacity fade when the system has asked
    /// for reduced motion. Anything that slides, scales or offsets on
    /// appearance should go through here rather than naming `.transition`
    /// directly.
    @ViewBuilder
    func sumiTransition(_ transition: AnyTransition) -> some View {
        self.transition(MotionPolicy.reduce ? .opacity : transition)
    }

    /// Renders a background material only when the system allows it, and a
    /// solid card fill otherwise. The reduce-transparency setting exists
    /// because a blurred panel over a bright poster is unreadable, and every
    /// vibrancy backdrop in the app is exactly that case.
    @ViewBuilder
    func sumiMaterialBackground(_ material: Material, fallback: Color = SumiTheme.card) -> some View {
        if MotionPolicy.reduceTransparency {
            self.background(fallback)
        } else {
            self.background(material)
        }
    }
}

// MARK: - House transitions

/// The app's one way of making things arrive. Everything that used to be a
/// bare `.transition(.opacity)` names its occasion here instead, so the
/// style lives in this file and a call site only says what it is.
///
/// Every removal is a plain fade. An overlay or page that shrank on its way
/// out fought the detail page morphing back underneath it (see
/// `RootView`'s detail transition), and a leaving view never needs to be
/// looked at.
public extension AnyTransition {
    /// A rail section replacing another: the new one comes from the
    /// direction of travel down the rail, so two clicks in a row read as
    /// moving through a list rather than as one picture swapped for another.
    /// The old one only fades, by the rule above: a sidebar click from an
    /// open page sends its poster back to a card in that section.
    static func sumiSection(movingDown: Bool) -> AnyTransition {
        .asymmetric(insertion: .offset(y: movingDown ? 24 : -24).combined(with: .opacity), removal: .opacity)
    }

    /// A sheet, dialog or full-window overlay coming up over the page.
    static var sumiOverlay: AnyTransition {
        .asymmetric(insertion: .scale(scale: 0.94).combined(with: .opacity), removal: .opacity)
    }

    /// A row, group or card joining a list.
    static var sumiRow: AnyTransition {
        .asymmetric(insertion: .offset(y: 10).combined(with: .opacity), removal: .opacity)
    }

    /// A loaded image replacing its placeholder: it settles from slightly
    /// large, which is what makes a shelf filling in read as arriving rather
    /// than as a grey box changing colour. Only through
    /// `CachedAsyncImage(settles:)`, whose callers clip.
    static var sumiImage: AnyTransition {
        .asymmetric(insertion: .scale(scale: 1.04).combined(with: .opacity), removal: .opacity)
    }
}

public extension View {
    /// A list row's arrival, delayed by its position so a list fills in
    /// top to bottom. Capped at eight steps: a 40-row list at 30 ms each
    /// would still be arriving a second and a quarter after the click.
    func sumiRowTransition(index: Int) -> some View {
        let delay = Double(min(index, 8)) * 0.03 * MotionPolicy.slowMotion
        // Removal is `.identity`: an animation attached to a transition also
        // times its removal, so on a season switch the old rows lingered
        // with the same delays, still taking space in the stack, and the new
        // ones arrived below them before the list jumped up.
        return transition(
            MotionPolicy.reduce ? .opacity : .asymmetric(
                insertion: AnyTransition.offset(y: 10).combined(with: .opacity).animation(.sumi(.arrive).delay(delay)),
                removal: .identity
            )
        )
    }
}
