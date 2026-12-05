import SwiftUI

// Text and small details arriving with their page. Each of these plays once,
// when the view it sits on first appears, and never on a data refresh: the
// home feed re-renders whenever AniList answers, and a title that rose again
// on every answer would read as flicker, not as motion.

// MARK: - Arrival window

public extension EnvironmentValues {
    /// When the page, section or tab this view sits in arrived. Reveals
    /// below play only for a view that first appears soon after it.
    @Entry var sumiArrival: Date = .distantPast
    /// The arrival swaps a sibling page in place: only the title rolls.
    @Entry var sumiArrivalQuiet = false
    /// Where sibling pages pair their blocks (`sumiSiblingMatch`).
    @Entry var sumiSiblingNamespace: Namespace.ID? = nil
}

private struct SumiSiblingMatch: ViewModifier {
    let id: String?
    @Environment(\.sumiSiblingNamespace) private var namespace

    func body(content: Content) -> some View {
        if let id, let namespace {
            content.matchedGeometryEffect(id: "sibling-\(id)", in: namespace)
        } else {
            content
        }
    }
}

public extension View {
    /// Pairs this block with the one of the same `id` on a sibling page
    /// (Anime and Manga), so a header switch moves and resizes it into
    /// the other page's layout. A cross-fade alone read as the whole page
    /// reloading (owner: "it doesnt animate it just fades"). A block with
    /// no counterpart on the other page fades as before.
    func sumiSiblingMatch(_ id: String?) -> some View {
        modifier(SumiSiblingMatch(id: id))
    }
}

/// Whether a view appearing now still counts as part of its page's arrival.
/// Inside a lazy stack, scrolling builds rows long after the page came in,
/// and a reveal keyed on `onAppear` alone replayed on every row that
/// scrolled into view. Data that lands a moment after the page (a shelf
/// filled from the network) still arrives with it.
private func sumiIsArriving(since arrival: Date) -> Bool {
    !MotionPolicy.reduce && Date.now.timeIntervalSince(arrival) < 1.2 * MotionPolicy.slowMotion
}

private struct SumiArrivalScope: ViewModifier {
    let quiet: Bool
    @State private var arrivedAt = Date.now

    func body(content: Content) -> some View {
        content
            .environment(\.sumiArrival, arrivedAt)
            .environment(\.sumiArrivalQuiet, quiet)
    }
}

/// A view's children rising into place one after another as it arrives:
/// each subview gets `sumiRise(order:)` by position. Wrap the children of a
/// page's stack in it rather than numbering each block by hand.
public struct SumiCascade<Content: View>: View {
    private let start: Int
    private let content: Content

    public init(startingAt start: Int = 0, @ViewBuilder content: () -> Content) {
        self.start = start
        self.content = content()
    }

    public var body: some View {
        Group(subviews: content) { subviews in
            ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                // 20pt, not the 8 a single line uses: under the fade, a
                // whole block moving 8pt read as nothing but the fade.
                subview.sumiRise(order: start + index, distance: 20)
            }
        }
    }
}

// MARK: - Leaving

public extension EnvironmentValues {
    /// True for the length of a page's removal transition.
    @Entry var sumiDeparting = false
}

/// Set by a page's removal transition, so the parts of the page can leave
/// on their own terms while the page itself only fades. A detail page
/// opened from a shelf carries its poster back to the card it came from,
/// and moving the whole page would move the poster off the path it is
/// flying; moving the text beside it does not.
public struct SumiDeparting: ViewModifier {
    let departing: Bool

    public init(_ departing: Bool) {
        self.departing = departing
    }

    public func body(content: Content) -> some View {
        content.environment(\.sumiDeparting, departing)
    }
}

private struct SumiDepart: ViewModifier {
    let distance: CGFloat
    @Environment(\.sumiDeparting) private var departing

    func body(content: Content) -> some View {
        content
            .opacity(departing ? 0 : 1)
            .offset(y: departing ? distance : 0)
    }
}

// MARK: - Title, word by word

private struct SumiWordIndex: TextAttribute {
    let index: Int
}

/// Draws each word of a title rising out of a blur, one after another.
/// The words are runs tagged with `SumiWordIndex`, so a title that wraps
/// keeps its words whole and the stagger follows reading order.
private struct SumiWordRiseRenderer: TextRenderer, Animatable {
    var progress: Double
    let wordCount: Int

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        // Each word takes 45% of the whole run and starts a fixed step after
        // the last, so a two-word title and a nine-word one both finish
        // together instead of the long one taking three times as long.
        let span = 0.45
        let step = wordCount > 1 ? (1 - span) / Double(wordCount - 1) : 0
        for line in layout {
            for run in line {
                let index = run[SumiWordIndex.self]?.index ?? 0
                let local = min(max((progress - Double(index) * step) / span, 0), 1)
                // Cubic ease-out per word: the overall progress runs linearly,
                // so the settle has to come from here.
                let eased = 1 - pow(1 - local, 3)
                var copy = context
                copy.opacity = eased
                copy.translateBy(x: 0, y: (1 - eased) * 10)
                if eased < 1 {
                    copy.addFilter(.blur(radius: (1 - eased) * 6))
                }
                copy.draw(run)
            }
        }
    }
}

/// A page title that rises word by word as the page arrives. Font, colour
/// and tracking come from the caller's modifiers, as for a `Text`.
/// Give it an `.id` of whatever the page is showing: the reveal is held in
/// its state, and a page reused for the next title would otherwise keep it.
public struct SumiTitleReveal: View {
    private let words: [String]
    @Environment(\.sumiArrival) private var arrival
    @State private var progress: Double?

    public init(_ text: String) {
        // Split keeping the space on the word before it, so the joined text
        // is the original string and wraps exactly where a plain `Text` would.
        var parts: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if character == " " {
                parts.append(current)
                current = ""
            }
        }
        if !current.isEmpty { parts.append(current) }
        words = parts
    }

    public var body: some View {
        words.enumerated()
            .reduce(Text(verbatim: "")) { text, word in
                Text("\(text)\(Text(verbatim: word.element).customAttribute(SumiWordIndex(index: word.offset)))")
            }
            .textRenderer(SumiWordRiseRenderer(
                progress: progress ?? (sumiIsArriving(since: arrival) ? 0 : 1),
                wordCount: words.count
            ))
            .onAppear {
                guard progress == nil else { return }
                guard sumiIsArriving(since: arrival) else { progress = 1; return }
                progress = 0
                withAnimation(.linear(duration: 0.6 * MotionPolicy.slowMotion)) {
                    progress = 1
                }
            }
    }
}

// MARK: - Lines rising in order

/// The shared shape of every reveal here: hidden on its first frame only if
/// it is arriving, then animated in once, then never again.
private struct SumiReveal: ViewModifier {
    let delay: Double
    var playsWhenQuiet = false
    let effect: (AnyView, Bool) -> AnyView
    @Environment(\.sumiArrival) private var arrival
    @Environment(\.sumiArrivalQuiet) private var quiet
    @State private var shown: Bool?

    private var arriving: Bool {
        sumiIsArriving(since: arrival) && (playsWhenQuiet || !quiet)
    }

    func body(content: Content) -> some View {
        effect(AnyView(content), shown ?? !arriving)
            .onAppear {
                guard shown == nil else { return }
                guard arriving else { shown = true; return }
                shown = false
                withAnimation(.sumi(.arrive).delay(delay * MotionPolicy.slowMotion)) {
                    shown = true
                }
            }
    }
}



public extension View {
    /// Grows a progress fill in from the leading edge as its page arrives.
    /// The fill's own `scaleEffect` is multiplied by this one, so the
    /// caller's percentage stays the only place the length is decided.
    func sumiGrow() -> some View {
        modifier(SumiReveal(delay: 0.15) { view, shown in
            // Not 0: a zero scale is a singular transform, which Core
            // Animation refuses to invert.
            AnyView(view.scaleEffect(x: shown ? 1 : 0.001, y: 1, anchor: .leading))
        })
    }

    /// Rises 8pt into place when it first appears, `order` steps of 70 ms
    /// after the page arrives: title 0, the line under it 1, and so on.
    /// Capped at ten steps, so a long list is fully in within 0.7 s.
    func sumiRise(order: Int, distance: CGFloat = 8) -> some View {
        modifier(SumiReveal(delay: Double(min(order, 10)) * 0.07) { view, shown in
            AnyView(view.opacity(shown ? 1 : 0).offset(y: shown ? 0 : distance))
        })
    }

    /// Rolls up from below its own line, clipped to it, the way a counter
    /// turns over. For a page header's title.
    func sumiRoll() -> some View {
        modifier(SumiReveal(delay: 0, playsWhenQuiet: true) { view, shown in
            // A line's height for a 19pt heading; the clip hides it below.
            AnyView(view.opacity(shown ? 1 : 0).offset(y: shown ? 0 : 24).clipped())
        })
    }

    /// Slides in from the trailing edge, `order` steps after its shelf
    /// arrives: a shelf fills in the direction it scrolls.
    func sumiSlideIn(order: Int) -> some View {
        modifier(SumiReveal(delay: Double(min(order, 10)) * 0.05) { view, shown in
            AnyView(view.opacity(shown ? 1 : 0).offset(x: shown ? 0 : 40))
        })
    }

    /// Sinks and fades while the page it sits on is being removed.
    func sumiDepart(distance: CGFloat = 16) -> some View {
        modifier(SumiDepart(distance: distance))
    }

    /// Starts a new arrival window for everything inside: put it inside the
    /// `.id` that remounts a section, page or tab, so each remount is an
    /// arrival and nothing else is.
    func sumiArrivalScope(quiet: Bool = false) -> some View {
        modifier(SumiArrivalScope(quiet: quiet))
    }
}
