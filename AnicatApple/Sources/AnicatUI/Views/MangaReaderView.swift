import SwiftUI

public struct MangaReaderView: View {
    public enum ReadingMode: String, CaseIterable, Identifiable {
        case single = "Single Page"
        case double = "Double Page"
        case webtoon = "Vertical Scroll"
        
        public var id: String { rawValue }

        /// The raw values are what `ReaderPreferences` stores, so the words on
        /// screen live here; recasing a raw value would reset every saved mode.
        var label: String {
            switch self {
            case .single: return "Single page"
            case .double: return "Double page"
            case .webtoon: return "Vertical scroll"
            }
        }
    }

    public enum ReadingDirection: String, CaseIterable, Identifiable {
        case rtl = "RTL (Manga)"
        case ltr = "LTR (Webtoon/Comic)"

        public var id: String { rawValue }

        /// Positive x is to the right on screen. A right-to-left book advances
        /// leftwards, so the page arriving during a forward turn comes in from
        /// the left and the one leaving exits to the right.
        var forwardSlideSign: CGFloat { self == .rtl ? -1 : 1 }
    }

    /// How a reading mode takes pointer and keyboard input. Pointer and
    /// keyboard are one decision, not two: a mode that turns a page on an
    /// arrow key is the same mode that splits the frame into tap zones, and
    /// a mode that scrolls has to let both the scroll wheel and the arrow
    /// keys reach the scroll view.
    public enum InputMode {
        /// Outer thirds turn the page, the middle third toggles the
        /// controls, and left/right arrows turn the page.
        case pageTurn
        /// The scroll view owns the gesture: nothing is laid over it, the
        /// tap to toggle the controls rides on the page rows inside the
        /// scroll content, and arrow keys are passed on untouched.
        case scroll
    }

    public let title: String
    public let chapterTitle: String
    public let pageURLs: [URL]
    public let onPageChanged: (Int) -> Void
    public let onNextChapter: () -> Void
    public let onPrevChapter: () -> Void
    public let onClose: () -> Void

    /// In `.double` this is the *first* page of the open spread, not an
    /// arbitrary page inside it, so `onPageChanged` keeps meaning the same
    /// thing to the Handoff advertisement in every mode.
    @State private var currentPageIndex: Int = 0
    /// The webtoon column's position as the page row at its top edge. Rows'
    /// `onAppear` used to stand in for "the page being read", but a
    /// LazyVStack builds rows ahead of the viewport, so the page recorded was
    /// whichever was built last, and the column opened at its first page
    /// whatever page the chapter had been left on.
    @State private var webtoonPosition: ScrollPosition
    /// Where the reader was when the app went to the background, put back on
    /// return. Coming back from another app the phone's webtoon column
    /// landed pages away from where it was left.
    @State private var backgroundPage: Int?
    @Environment(\.scenePhase) private var scenePhase
    @State private var readingMode: ReadingMode
    @State private var readingDirection: ReadingDirection
    @State private var offsetCover: Bool
    @State private var pageGaps: Bool
    /// The paged mode "Paged" returns to. The toolbar offers Paged / Scroll,
    /// and single or double is chosen in the settings popover; without this
    /// a reader on double pages who looked at the scroll came back to single.
    @State private var lastPagedMode: ReadingMode
    @State private var showSettings = false
    /// Whether this chapter's finish went out to AniList, for the line on the
    /// end-of-chapter card. Kept apart from `syncToast`, which clears itself
    /// after two seconds, long before a reader scrolls down to the card.
    @State private var chapterSynced = false
    /// One automatic chapter turn per chapter. The sentinel under the card
    /// can appear more than once while the next chapter's pages load, and
    /// each appearance would otherwise skip another chapter.
    @State private var didAutoAdvance = false
    /// Chrome pinned by a tap. Cleared by scrolling: reading is the reason
    /// the reader is open, and a bar sitting over
    /// the page is the app talking over the thing being read.
    @State private var showControls: Bool = true
    /// Chrome asked for by putting the pointer at the top or bottom edge --
    /// the same gesture a video player's controls answer to. Kept apart from
    /// the pinned flag so a tap in the middle of the page is not undone by
    /// the next hover event.
    @State private var hoverChrome: Bool = false
    @State private var readerHeight: CGFloat = 0

    /// How close to an edge the pointer has to be. Deep enough that the bar
    /// it summons is already under the pointer, shallow enough that reading
    /// with the pointer resting mid-page never triggers it.
    private static let edgeReveal: CGFloat = 96

    /// The settings popover counts as wanting the chrome: it hangs off the
    /// top bar, and the pointer moving into it leaves the edge band, which
    /// would take the bar away and close the popover under the pointer.
    private var chromeVisible: Bool { showControls || hoverChrome || showSettings }

    @State private var finalZoom: CGFloat = 1.0
    /// The pinch in flight and where a zoomed page has been dragged to. Not
    /// `@State` of this view: they change every frame of a gesture, and each
    /// change re-ran this whole body, the webtoon column with it, which made
    /// a sideways drag on the phone visibly stutter while vertical scrolling
    /// (the scroll view's own) stayed smooth. Only `ZoomPanTransform` reads
    /// them, so only it is redrawn.
    @State private var zoomPan = ZoomPan()

    /// On the phone a zoomed page is dragged around rather than turned: the
    /// same finger cannot mean both. The Mac pans nothing and keeps its
    /// click zones.
    private var zoomOwnsDrag: Bool {
        #if os(iOS)
        finalZoom > 1
        #else
        false
        #endif
    }

    /// Keeps the zoomed page covering the frame. Webtoon only pans sideways:
    /// its scroll view already moves it up and down.
    private func clampedPan(_ offset: CGSize, in size: CGSize) -> CGSize {
        let spare = max(finalZoom - 1, 0) / 2
        let maxX = size.width * spare
        let maxY = readingMode == .webtoon ? 0 : size.height * spare
        return CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY)
        )
    }

    private func resetZoom() {
        finalZoom = 1
        zoomPan.live = 1
        zoomPan.offset = .zero
        zoomPan.start = .zero
    }
    @State private var wasFullScreenBeforeOpen: Bool = false
    @State private var prefetcher = PagePrefetcher()
    /// Which pages turned out to be wide enough to be a double-page spread of
    /// their own. Learned from the decoded pixels rather than declared: a page
    /// list is URLs, and nothing in it says how a page is shaped.
    @State private var wideIndices: Set<Int> = []
    @State private var lastTurnWasForward = true
    @State private var didPreloadNextChapter = false
    @State private var didFinishChapter = false
    @State private var syncToast = false
    @State private var swipeMonitor = TrackpadSwipeMonitor()
    /// The catalog id the per-title preferences are keyed on, read once at
    /// construction. `nil` for a title with no AniList entry behind it, which
    /// `ReaderPreferences` folds onto the global keys.
    private let catalogId: Int64?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool

    // The statics below are `nonisolated` because `View` is `@MainActor` and
    // a static member inherits that. Swift Testing runs its tests off the main
    // actor, and the executor check the compiler put inside `prefetchIndices`'s
    // filter closure trapped the whole test process (SIGTRAP in
    // `dispatch_assert_queue`) before the first expectation ran. Nothing here
    // touches view state, so the isolation was never needed.

    /// Gap between the two pages of a spread; also subtracted from the width
    /// each page is fitted into.
    nonisolated static let spreadSpacing: CGFloat = 4
    /// The webtoon column's cap, shared with the fit so a page is not decoded
    /// for a width the column never reaches.
    nonisolated static let webtoonMaxWidth: CGFloat = 800
    /// Above this width-over-height ratio a page is a printed double spread
    /// already and must stand alone; pairing it with a neighbour would draw
    /// two half-width pages where one full-width one belongs. 1.2 rather than
    /// 1.0 because a portrait page scanned with its facing gutter runs a
    /// little past square without being a spread.
    nonisolated static let spreadAspectThreshold: CGFloat = 1.2
    /// How far a page slides while it crossfades. Small on purpose: the turn
    /// reads as a cut with a direction, not as a carousel.
    nonisolated static let pageSlide: CGFloat = 6

    public init(
        title: String,
        chapterTitle: String,
        pageURLs: [URL],
        initialPage: Int = 0,
        onPageChanged: @escaping (Int) -> Void = { _ in },
        onNextChapter: @escaping () -> Void = {},
        onPrevChapter: @escaping () -> Void = {},
        onClose: @escaping () -> Void = {}
    ) {
        self.title = title
        self.chapterTitle = chapterTitle
        self.pageURLs = pageURLs
        self._currentPageIndex = State(initialValue: initialPage)
        self._webtoonPosition = State(initialValue: ScrollPosition(id: initialPage, anchor: .top))
        self.onPageChanged = onPageChanged
        self.onNextChapter = onNextChapter
        self.onPrevChapter = onPrevChapter
        self.onClose = onClose
        // `AppModel.openReader` points the bridge at the session on this same
        // actor immediately before assigning `activeReadingSession`, which is
        // what causes this view to be built, so the id is already there and
        // the preferences below are the title's own from the first frame.
        let catalogId = ReaderBridge.shared.catalogId
        self.catalogId = catalogId
        let mode = ReaderPreferences.mode(catalogId: catalogId)
        self._readingMode = State(initialValue: mode)
        self._lastPagedMode = State(initialValue: mode == .webtoon ? .single : mode)
        self._pageGaps = State(initialValue: ReaderPreferences.hasPageGaps(catalogId: catalogId))
        self._readingDirection = State(
            initialValue: ReaderPreferences.isRightToLeft(catalogId: catalogId) ? .rtl : .ltr
        )
        self._offsetCover = State(initialValue: ReaderPreferences.offsetsCover(catalogId: catalogId))
    }

    // MARK: - Spread pairing

    /// Pairs pages into what is drawn at once.
    ///
    /// Every mode but `.double` is one page at a time, so this only has to
    /// answer for spreads: a wide page is a printed spread already and stands
    /// alone, and `offsetCover` puts the first page alone so every pair after
    /// it lands on the pairing the book was printed with — a cover is a single
    /// leaf, and without the offset every spread in the volume is off by one.
    ///
    /// `wideIndices` is what the reader has decoded so far, so a page can turn
    /// out wide after its spread was already laid out and the spreads after it
    /// shift by one. That reflow is the cost of not knowing a page's shape
    /// before fetching it: a page list is URLs. The prefetch window answers
    /// for the pages ahead, so a turn lands on a spread already known to be
    /// one — but the *opening* spread of a chapter is drawn before anything in
    /// it has been decoded, so a wide cover re-pairs itself a frame later.
    /// "Offset cover" is the setting that avoids that on a title where it
    /// happens every chapter.
    nonisolated static func spreads(pageCount: Int, wideIndices: Set<Int>, offsetCover: Bool) -> [[Int]] {
        guard pageCount > 0 else { return [] }
        var result: [[Int]] = []
        var index = 0
        if offsetCover {
            result.append([0])
            index = 1
        }
        while index < pageCount {
            if wideIndices.contains(index) {
                result.append([index])
                index += 1
            } else if index + 1 < pageCount, !wideIndices.contains(index + 1) {
                result.append([index, index + 1])
                index += 2
            } else {
                // Either the last page of an odd chapter, or the page before a
                // wide one: both stand alone rather than being paired with
                // something that cannot share the frame.
                result.append([index])
                index += 1
            }
        }
        return result
    }

    /// Which spread `page` falls in. A page can briefly be outside every
    /// spread while a chapter is being replaced, so the clamp is the answer
    /// rather than a crash.
    nonisolated static func spreadIndex(containing page: Int, spreads: [[Int]]) -> Int {
        guard !spreads.isEmpty else { return 0 }
        return spreads.firstIndex(where: { $0.contains(page) }) ?? min(max(page, 0), spreads.count - 1)
    }

    private var currentSpreads: [[Int]] {
        Self.spreads(pageCount: pageURLs.count, wideIndices: wideIndices, offsetCover: offsetCover)
    }

    /// The pages drawn right now, in page order. Reading direction is applied
    /// where they are laid out, not here, so the prefetch and the progress
    /// readout never have to think about it.
    private var visiblePages: [Int] {
        switch readingMode {
        case .single, .webtoon:
            return pageURLs.indices.contains(currentPageIndex) ? [currentPageIndex] : []
        case .double:
            let spreads = currentSpreads
            guard !spreads.isEmpty else { return [] }
            return spreads[Self.spreadIndex(containing: currentPageIndex, spreads: spreads)]
        }
    }

    private func turnPage(forward: Bool) {
        let next: Int
        switch readingMode {
        case .single, .webtoon:
            next = min(max(currentPageIndex + (forward ? 1 : -1), 0), max(pageURLs.count - 1, 0))
        case .double:
            let spreads = currentSpreads
            guard !spreads.isEmpty else { return }
            let current = Self.spreadIndex(containing: currentPageIndex, spreads: spreads)
            let target = min(max(current + (forward ? 1 : -1), 0), spreads.count - 1)
            next = spreads[target][0]
        }
        guard next != currentPageIndex else {
            // Already on the last spread, so this turn is what finishes the
            // chapter; a reader who never turns again would otherwise never
            // reach the sync below.
            if forward { noteReadingPosition(currentPageIndex) }
            return
        }
        lastTurnWasForward = forward
        withAnimation(pageAnimation) { currentPageIndex = next }
        onPageChanged(next)
        noteReadingPosition(next)
    }

    // MARK: - Chapter preload and AniList sync

    /// How far through the chapter the reader has got, as the fraction of
    /// pages behind them once what is on screen has been read.
    ///
    /// Derived from `page` rather than from `visiblePages`, which reads
    /// `currentPageIndex`: this is called from `turnPage` immediately after
    /// that state is written, and a fraction computed against the page the
    /// reader has just left is one spread short of the truth.
    private func readFraction(at page: Int) -> Double {
        guard pageURLs.count > 0 else { return 0 }
        let lastShown: Int
        switch readingMode {
        case .single, .webtoon:
            lastShown = page
        case .double:
            let spreads = currentSpreads
            let index = Self.spreadIndex(containing: page, spreads: spreads)
            lastShown = spreads.indices.contains(index) ? (spreads[index].last ?? page) : page
        }
        return Double(max(page, lastShown) + 1) / Double(pageURLs.count)
    }

    private func noteReadingPosition(_ page: Int) {
        let fraction = readFraction(at: page)
        if !didPreloadNextChapter, fraction >= ReaderBridge.preloadThreshold {
            didPreloadNextChapter = true
            ReaderBridge.shared.preloadNextChapter()
        }
        guard !didFinishChapter, fraction >= 1.0 else { return }
        didFinishChapter = true
        Task {
            guard await ReaderBridge.shared.finishChapter() else { return }
            chapterSynced = true
            withAnimation(.snappy) { syncToast = true }
            try? await Task.sleep(for: .seconds(2.2))
            withAnimation(.snappy) { syncToast = false }
        }
    }

    // MARK: - Motion

    private var pageAnimation: Animation? {
        reduceMotion ? nil : .snappy
    }

    /// Crossfade with a short slide in the direction of travel. Under Reduce
    /// Motion the slide is dropped and the crossfade stays: a page turn with
    /// no visual acknowledgement at all reads as a dropped key press.
    private var pageTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        let sign = readingDirection.forwardSlideSign * (lastTurnWasForward ? 1 : -1)
        return .asymmetric(
            insertion: .offset(x: Self.pageSlide * sign).combined(with: .opacity),
            removal: .offset(x: -Self.pageSlide * sign).combined(with: .opacity)
        )
    }

    private func notePageSize(index: Int, size: CGSize) {
        guard size.height > 0 else { return }
        let isWide = size.width / size.height > Self.spreadAspectThreshold
        if isWide, !wideIndices.contains(index) {
            withAnimation(pageAnimation) { _ = wideIndices.insert(index) }
        } else if !isWide, wideIndices.contains(index) {
            withAnimation(pageAnimation) { _ = wideIndices.remove(index) }
        }
    }

    // MARK: - Prefetch window and page fit

    /// The pages to warm around `current`, most useful first: the next turn,
    /// the turn after it, then one turn back. A page turn is a hard cut, so
    /// the next page must be decoded before the key is pressed; the second
    /// page ahead covers a reader who turns faster than one page fetches;
    /// one turn back covers the glance back at the previous page. Reading
    /// direction plays no part: RTL only decides which side of a spread a
    /// page is drawn on, not which page comes next.
    ///
    /// In double mode a turn is two pages and a back turn shows two pages,
    /// so the window is one spread ahead and one spread behind rather than
    /// two spreads ahead: four extra decodes of 2000px+ pages is the most a
    /// reading pace justifies keeping warm.
    ///
    /// In webtoon mode `current` is the page whose row most recently came
    /// into view, which while scrolling down is the last visible one; the
    /// window beyond it is what the scroll is about to reveal.
    /// Webtoon scrolls, every other mode turns pages. `nonisolated` for the
    /// same reason as the members below it.
    nonisolated static func inputMode(for mode: ReadingMode) -> InputMode {
        mode == .webtoon ? .scroll : .pageTurn
    }

    nonisolated static func prefetchIndices(
        current: Int,
        pageCount: Int,
        mode: ReadingMode,
        wideIndices: Set<Int> = [],
        offsetCover: Bool = false
    ) -> [Int] {
        let shown: Set<Int>
        let candidates: [Int]
        switch mode {
        case .single, .webtoon:
            shown = [current]
            candidates = [current + 1, current + 2, current - 1]
        case .double:
            // Read off the spread list rather than assumed to be pairs at even
            // offsets: with a wide page or an offset cover in the chapter, a
            // fixed `current + 2` warms a page from the middle of a spread and
            // leaves the one actually about to be shown cold.
            let spreads = spreads(pageCount: pageCount, wideIndices: wideIndices, offsetCover: offsetCover)
            guard !spreads.isEmpty else { return [] }
            let index = spreadIndex(containing: current, spreads: spreads)
            shown = Set(spreads[index])
            let ahead = spreads.indices.contains(index + 1) ? spreads[index + 1] : []
            let behind = spreads.indices.contains(index - 1) ? spreads[index - 1] : []
            candidates = ahead + behind
        }
        return candidates.filter { $0 >= 0 && $0 < pageCount && !shown.contains($0) }
    }

    /// The pixel box a page is fitted into for `mode` in a `container` of
    /// points, at `displayScale` and the settled pinch `zoom`. Sizes are
    /// rounded up to 64px so a live window resize does not re-decode every
    /// page at each intermediate width; rounding up keeps the decode at or
    /// above the displayed size, never below it.
    ///
    /// Zoom is part of the box because `scaleEffect` magnifies whatever was
    /// decoded: a page decoded for the unzoomed frame and then pinched to
    /// 3.5x would be blurrier than the plain `AsyncImage` it replaces. The
    /// cap at native size in the loader means this never decodes more than
    /// the source has.
    nonisolated static func pageFit(mode: ReadingMode, container: CGSize, displayScale: CGFloat, zoom: CGFloat = 1) -> ImageFit {
        let scale = max(displayScale, 1) * max(zoom, 1)
        func px(_ points: CGFloat) -> CGFloat {
            let pixels = max(points, 1) * scale
            return (pixels / 64).rounded(.up) * 64
        }
        switch mode {
        case .single:
            return .box(width: px(container.width), height: px(container.height))
        case .double:
            // A lone final page draws at the full width, but any portrait page
            // is height-limited long before that, so the half width holds.
            return .box(width: px((container.width - spreadSpacing) / 2), height: px(container.height))
        case .webtoon:
            return .box(width: px(min(container.width, webtoonMaxWidth)), height: nil)
        }
    }

    private struct PrefetchPlan: Hashable {
        let urls: [URL]
        let fit: ImageFit
    }

    private func prefetchPlan(fit: ImageFit) -> PrefetchPlan {
        let indices = Self.prefetchIndices(
            current: currentPageIndex,
            pageCount: pageURLs.count,
            mode: readingMode,
            wideIndices: wideIndices,
            offsetCover: offsetCover
        )
        return PrefetchPlan(urls: indices.map { pageURLs[$0] }, fit: fit)
    }

    public var body: some View {
        ZStack {
            SumiTheme.background
                .ignoresSafeArea()

            // Page Render Content. The GeometryReader is what tells the
            // decoder how large a page is drawn; without it the only size
            // available is a poster-grid guess.
            GeometryReader { geo in
                let fit = Self.pageFit(mode: readingMode, container: geo.size, displayScale: displayScale, zoom: finalZoom)
                Group {
                    switch readingMode {
                    case .webtoon:
                        webtoonView(fit: fit)
                    case .single:
                        singlePageView(fit: fit)
                    case .double:
                        doublePageView(fit: fit)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .modifier(ZoomPanTransform(state: zoomPan, finalZoom: finalZoom))
                // Tap zones only apply for paged modes: webtoon already turns pages
                // by scrolling, and a left/right split there would fight the scroll gesture.
                // Middle third toggles controls (matches the old whole-page tap);
                // outer thirds turn pages, mirrored by reading direction.
                //
                // Webtoon gets no overlay at all. A full-size `Color.clear`
                // with an `onTapGesture` was laid over the ScrollView to
                // toggle the controls, and it ate every scroll event before
                // the scroll view saw one: the trackpad did nothing in
                // webtoon mode, while keyboard scrolling still worked because
                // that arrives through the responder chain rather than as a
                // hit-tested gesture. Its tap now rides on the page rows
                // inside the scroll content, where a tap gesture and a scroll
                // coexist.
                .overlay {
                    if Self.inputMode(for: readingMode) == .pageTurn, !zoomOwnsDrag {
                        HStack(spacing: 0) {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture { turnPage(forward: readingDirection == .rtl) }
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.smooth) { showControls.toggle() }
                                }
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture { turnPage(forward: readingDirection == .ltr) }
                        }
                        // A horizontal swipe turns the page on the phone.
                        // The Mac gets this from `TrackpadSwipeMonitor`,
                        // which is an NSEvent monitor and a no-op here, so
                        // without this the only page turn on a phone was
                        // the outer-third tap. 40pt so a pinch that drifts
                        // sideways does not also turn a page.
                        #if os(iOS)
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 40)
                                .onEnded { value in
                                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                                    let swipedLeft = value.translation.width < 0
                                    // Swiping left pulls the next page in from
                                    // the right in LTR; in RTL the next page is
                                    // on the left, so the same swipe goes back.
                                    turnPage(forward: swipedLeft == (readingDirection == .ltr))
                                }
                        )
                        #endif
                    }
                }
                // Outside the overlay rather than on the pages under it: the
                // page-turn zones above took every touch, so on the phone a
                // pinch over a paged chapter never reached the gesture.
                // The reader is not on the TV, and the pinch is not in its SDK.
                #if !os(tvOS)
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in
                            // A hard pinch-in on a trackpad drives `value`
                            // to 0, and a scale of 0 on the webtoon scroll
                            // view is a singular transform: AppKit asserts
                            // in NSCGSizeApplyInverseAffineTransform and the
                            // app aborts (a user's M1, macOS 26.4.1). Held
                            // at the unzoomed size, where onEnded settles it
                            // anyway.
                            zoomPan.live = max(value, 1 / finalZoom)
                        }
                        .onEnded { value in
                            finalZoom = min(max(finalZoom * value, 1.0), 3.5)
                            zoomPan.live = 1.0
                            zoomPan.offset = clampedPan(zoomPan.offset, in: geo.size)
                            zoomPan.start = zoomPan.offset
                        }
                )
                #endif
                #if os(iOS)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            let proposed = CGSize(
                                width: zoomPan.start.width + value.translation.width,
                                height: zoomPan.start.height + value.translation.height
                            )
                            zoomPan.offset = clampedPan(proposed, in: geo.size)
                        }
                        // Coasts to where the flick was heading, as the scroll
                        // view does vertically; stopping dead under the finger
                        // made a sideways flick feel stuck next to it.
                        .onEnded { value in
                            let target = clampedPan(CGSize(
                                width: zoomPan.start.width + value.predictedEndTranslation.width,
                                height: zoomPan.start.height + value.predictedEndTranslation.height
                            ), in: geo.size)
                            withAnimation(.smooth(duration: 0.45)) { zoomPan.offset = target }
                            zoomPan.start = target
                        },
                    including: zoomOwnsDrag ? .all : .subviews
                )
                #endif
                // `initial: true` warms the window for the page the reader
                // opens on; a plan keyed on the fit re-warms after a resize or
                // mode switch, since the cache is keyed on the fit too.
                .onChange(of: prefetchPlan(fit: fit), initial: true) { _, plan in
                    // The next chapter has to be warmed at the same fit or it
                    // is warmed into a cache slot this reader never reads.
                    ReaderBridge.shared.pageFit = plan.fit
                    prefetcher.replace(urls: plan.urls, fit: plan.fit) { url, size in
                        guard let index = pageURLs.firstIndex(of: url) else { return }
                        notePageSize(index: index, size: size)
                    }
                }
            }

            // Top Controls Bar
            if chromeVisible {
                VStack {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }

            if syncToast {
                VStack {
                    Spacer()
                    syncedBadge
                        .padding(.bottom, chromeVisible ? 72 : 24)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .background(
            GeometryReader { proxy in
                Color.clear.onAppear { readerHeight = proxy.size.height }
                    .onChange(of: proxy.size.height) { _, height in readerHeight = height }
            }
        )
        #if os(macOS)
        // Hover rather than a hit-testing strip: an overlay that could be
        // hovered would also swallow the trackpad over the top and bottom of
        // the page, which is the bug the tap handler on the row exists to
        // avoid. `onContinuousHover` reports the pointer without taking any
        // event away from the scroll view under it.
        .onContinuousHover { phase in
            guard case .active(let point) = phase, readerHeight > 0 else {
                if hoverChrome { withAnimation(.smooth) { hoverChrome = false } }
                return
            }
            let near = point.y < Self.edgeReveal || point.y > readerHeight - Self.edgeReveal
            if near != hoverChrome {
                withAnimation(.smooth) { hoverChrome = near }
            }
        }
        #endif
        // Scrolling puts the chrome away. In webtoon mode every row reports
        // itself as it appears, so this fires on the first page that scrolls
        // past -- which is exactly the moment the bars stop being wanted.
        .onChange(of: currentPageIndex) { _, _ in
            if showControls { withAnimation(.smooth) { showControls = false } }
            // A new page opens whole; in webtoon the index moves while the
            // zoomed column is being read, so the zoom stays.
            if readingMode != .webtoon { resetZoom() }
        }
        // Back from another app the webtoon column could sit pages away from
        // where it was left; the page at the top edge is put back.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                backgroundPage = currentPageIndex
            case .active:
                guard let page = backgroundPage else { return }
                backgroundPage = nil
                if readingMode == .webtoon, webtoonPosition.viewID(type: Int.self) != page {
                    webtoonPosition.scrollTo(id: page, anchor: .top)
                }
            default:
                break
            }
        }
        .focusable()
        .focused($isFocused)
        // The focus above exists only so the arrow keys below reach this
        // view; without this the system also drew its default focus ring,
        // a blue rectangle around the entire reader for as long as it was
        // open.
        .focusEffectDisabled()
        // `.ignored` rather than `.handled` in webtoon mode: `.handled`
        // swallows the key even when nothing acts on it, and the scroll view
        // gets its arrow-key scrolling through that same responder chain.
        .onKeyPress(.leftArrow) {
            guard Self.inputMode(for: readingMode) == .pageTurn else { return .ignored }
            turnPage(forward: readingDirection == .rtl)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard Self.inputMode(for: readingMode) == .pageTurn else { return .ignored }
            turnPage(forward: readingDirection == .ltr)
            return .handled
        }
        // A chapter turn replaces the page list without replacing the view:
        // RootView keeps one `if let session` branch with no `.id`, so this
        // view's identity survives and `State(initialValue: initialPage)` is
        // honoured only on the first chapter. Left alone, the next chapter
        // opened at the page the last one ended on — blank when it was
        // shorter — and counted as finished the instant it appeared.
        .onChange(of: pageURLs) { _, _ in
            currentPageIndex = 0
            wideIndices = []
            lastTurnWasForward = true
            didPreloadNextChapter = false
            didFinishChapter = false
            syncToast = false
            chapterSynced = false
            didAutoAdvance = false
            webtoonPosition = ScrollPosition(id: 0, anchor: .top)
            resetZoom()
            noteReadingPosition(0)
        }
        .onChange(of: readingMode) { _, mode in
            ReaderPreferences.setMode(mode, catalogId: catalogId)
            if mode != .webtoon { lastPagedMode = mode }
            resetZoom()
            if mode == .webtoon { webtoonPosition = ScrollPosition(id: currentPageIndex, anchor: .top) }
            updateSwipeMonitor()
        }
        .onChange(of: pageGaps) { _, gaps in
            ReaderPreferences.setPageGaps(gaps, catalogId: catalogId)
        }
        .onChange(of: readingDirection) { _, direction in
            ReaderPreferences.setRightToLeft(direction == .rtl, catalogId: catalogId)
        }
        .onChange(of: offsetCover) { _, offset in
            ReaderPreferences.setOffsetsCover(offset, catalogId: catalogId)
        }
        .onAppear {
            isFocused = true
            updateSwipeMonitor()
            // A one-page chapter is finished the moment it opens and is never
            // turned, so the threshold checks have to run once without a turn
            // or such a chapter would never sync.
            noteReadingPosition(currentPageIndex)
            #if os(macOS)
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                wasFullScreenBeforeOpen = window.styleMask.contains(.fullScreen)
                if !wasFullScreenBeforeOpen {
                    FullScreenGuard.toggle(on: window)
                }
            }
            #endif
        }
        .onDisappear {
            prefetcher.cancel()
            swipeMonitor.stop()
            #if os(macOS)
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                if window.styleMask.contains(.fullScreen) && !wasFullScreenBeforeOpen {
                    FullScreenGuard.toggle(on: window)
                }
            }
            #endif
        }
    }

    /// The trackpad swipe belongs to the paged modes only: webtoon *is* a
    /// scroll view, and consuming its horizontal scroll would be the same
    /// mistake as the overlay that used to swallow the vertical one.
    private func updateSwipeMonitor() {
        guard Self.inputMode(for: readingMode) == .pageTurn else {
            swipeMonitor.stop()
            return
        }
        swipeMonitor.start { rightward in
            turnPage(forward: (readingDirection == .rtl) == rightward)
        }
    }

    /// On the page's own ground colour: with the controls hidden it sits
    /// straight on the page art, and bare text vanished over a light page.
    /// A plain rectangle with a hairline, not a capsule with a check.
    private var syncedBadge: some View {
        Text("Synced to AniList")
            .sumiTabularMono(size: 11, weight: .medium)
            .foregroundColor(SumiTheme.foreground)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(SumiTheme.background.opacity(0.92))
            .clipShape(SumiRect(cornerRadius: SumiTheme.radiusSm))
            .overlay(SumiRect(cornerRadius: SumiTheme.radiusSm).stroke(SumiTheme.border, lineWidth: 1))
    }

    private func exitReader() {
        #if os(macOS)
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            if window.styleMask.contains(.fullScreen) && !wasFullScreenBeforeOpen {
                FullScreenGuard.toggle(on: window)
            }
        }
        #endif
        onClose()
    }

    // MARK: - Webtoon (Continuous Vertical) View
    private func webtoonView(fit: ImageFit) -> some View {
        webtoonColumn(fit: fit)
            .scrollPosition($webtoonPosition, anchor: .top)
            // A chapter turn keeps this view (see `onChange(of: pageURLs)`),
            // so without a fresh scroll view per chapter the next one
            // opened at the old scroll offset -- its last pages -- and
            // the rows, keyed by offset, went on drawing the previous
            // chapter's panels until each new page finished decoding.
            .id(pageURLs)
            .onChange(of: webtoonPosition) { _, position in
                guard let page = position.viewID(type: Int.self), page != currentPageIndex else { return }
                currentPageIndex = page
                onPageChanged(page)
            }
    }

    private func webtoonColumn(fit: ImageFit) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(spacing: pageGaps ? Self.pageGap : 0) {
                ForEach(Array(pageURLs.enumerated()), id: \.offset) { index, url in
                    ReaderPageImage(url: url, fit: fit, onDecoded: { notePageSize(index: index, size: $0) }) {
                        Rectangle()
                            .fill(SumiTheme.card)
                            .frame(height: 600)
                            .overlay(ProgressView())
                    } failure: {
                        Rectangle()
                            .fill(SumiTheme.card)
                            .frame(height: 300)
                            .overlay(
                                Image(anicat: "exclamationmark.triangle")
                                    .foregroundColor(SumiTheme.warning)
                            )
                    }
                    .id(index)
                    // The controls toggle lives on the row rather than on an
                    // overlay above the ScrollView, which is what used to
                    // swallow the trackpad. `contentShape` because the loaded
                    // page is aspect-fitted and does not fill the row it is
                    // drawn in, so the letterboxed strip either side would
                    // otherwise not be tappable.
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.smooth) { showControls.toggle() }
                    }
                    // The preload and the finish only, which want "this page
                    // came on screen"; which page is being read comes from
                    // `webtoonPosition`.
                    .onAppear { noteReadingPosition(index) }
                }
                if !pageURLs.isEmpty {
                    chapterEnd
                    // Siblings of the card, not inside it: a LazyVStack runs
                    // `onAppear` for everything in a row when the row is
                    // built, so a sentinel inside the card would fire as
                    // soon as the card came into view.
                    Color.clear
                        .frame(height: max(readerHeight, 400))
                    Color.clear
                        .frame(height: 1)
                        .onAppear {
                            guard !didAutoAdvance else { return }
                            didAutoAdvance = true
                            onNextChapter()
                        }
                }
            }
            // What `webtoonPosition` reads its page rows from.
            .scrollTargetLayout()
            .frame(maxWidth: Self.webtoonMaxWidth)
        }
    }

    /// Gap between pages when "Gaps between pages" is on.
    private static let pageGap: CGFloat = 12

    /// The card under the last page: whether the chapter reached AniList,
    /// and the way on. Below it sits one reader-height of empty column with
    /// a sentinel at its foot, so scrolling on past the card opens the next
    /// chapter. The spacer is what keeps that from firing on its own: with
    /// the sentinel straight under the card, a short chapter in a tall
    /// window would show it on the first frame and skip the chapter unread.
    private var chapterEnd: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                if chapterSynced {
                    Text("Marked read on AniList")
                        .sumiTabularMono(size: 11.5)
                        .foregroundColor(SumiTheme.success)
                }
                Text("End of chapter")
                    .font(.sumiHeading(size: 19, weight: .semibold))
                    .foregroundColor(SumiTheme.foreground)
                Text(chapterTitle)
                    .sumiTabularMono(size: 11.5)
                    .foregroundColor(SumiTheme.muted)
                    .lineLimit(1)
            }

            HStack(spacing: 14) {
                Text("Next chapter")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(SumiTheme.foreground)
                Spacer(minLength: 8)
                Button("Read next chapter", action: onNextChapter)
                    .sumiPrimaryButton()
            }
            .padding(14)
            .background(SumiTheme.card)
            .clipShape(SumiRect(cornerRadius: SumiTheme.radiusXl))
            .overlay(SumiRect(cornerRadius: SumiTheme.radiusXl).stroke(SumiTheme.border, lineWidth: 1))

            Text("Keep scrolling and the next chapter starts here on its own.")
                .sumiTabularMono(size: 11.5)
                .foregroundColor(SumiTheme.muted)
        }
        .padding(.horizontal, SumiTheme.spaceMd)
        .padding(.top, 34)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Single Page View
    private func singlePageView(fit: ImageFit) -> some View {
        // The ZStack is what lets the outgoing and incoming page occupy the
        // frame together for the length of the crossfade; in a plain `if` the
        // old page is gone before the new one is laid out and the transition
        // has nothing to cross into.
        ZStack {
            if pageURLs.indices.contains(currentPageIndex) {
                page(at: currentPageIndex, fit: fit)
                    .transition(pageTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Double Page View
    private func doublePageView(fit: ImageFit) -> some View {
        ZStack {
            let pages = visiblePages
            if !pages.isEmpty {
                HStack(spacing: Self.spreadSpacing) {
                    // Reading order is applied here and nowhere else: the
                    // spread is a list of pages in page order, and a
                    // right-to-left book simply draws that list mirrored.
                    ForEach(readingDirection == .rtl ? pages.reversed() : pages, id: \.self) { index in
                        page(at: index, fit: fit)
                    }
                }
                // Keyed on the spread, so a turn transitions the pair as one
                // unit. Keying the two pages individually crossfaded them out
                // of step and, in an HStack, moved the surviving one sideways
                // while the other faded.
                .id(pages)
                .transition(pageTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Keyed on the URL so a turn builds a fresh view. With one identity
    /// across turns, `State(initialValue:)` in the page's init is honored only
    /// once, so the prefetched page's synchronous cache hit never reached the
    /// first frame, and a turn to a page not yet fetched left the *previous*
    /// page on screen with nothing acknowledging the key press.
    private func page(at index: Int, fit: ImageFit) -> some View {
        ReaderPageImage(
            url: pageURLs[index],
            fit: fit,
            onDecoded: { notePageSize(index: index, size: $0) }
        ) {
            ProgressView()
        } failure: {
            Image(anicat: "exclamationmark.triangle")
                .foregroundColor(SumiTheme.warning)
        }
        .id(pageURLs[index])
    }

    // MARK: - Top Bar
    private var topBar: some View {
        Group {
            #if os(iOS)
            // The phone keeps the title and the settings up here and moves
            // the mode words to the bottom bar: with both toggles in one row
            // the bar wrapped to two lines over the first page.
            HStack(spacing: 10) {
                barTitle
                Spacer(minLength: 8)
                settingsButton
            }
            #else
            // Two rows when one does not fit: a narrow window cannot hold
            // the title and both toggles side by side.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    barTitle
                    Spacer()
                    barControls
                }
                VStack(alignment: .leading, spacing: 10) {
                    barTitle
                    barControls
                }
            }
            #endif
        }
        .padding(.horizontal, SumiTheme.spaceMd)
        .padding(.vertical, 10)
        // Clear of the window's transparent title strip, which takes the
        // click rather than passing it down: at a 16pt inset the top 12pt of
        // the close button was dead, and the same bug had the novel reader's
        // Close doing nothing when it was pressed near its top edge.
        #if os(macOS)
        .padding(.top, SyosetuReaderView.titleStripHeight)
        #endif
        .background(SumiTheme.background.opacity(0.95).ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { hairline }
    }

    private var hairline: some View {
        Rectangle().fill(SumiTheme.border).frame(height: 1)
    }

    private var barTitle: some View {
        HStack(spacing: 8) {
            Button(action: exitReader) {
                barGlyph("chevron.left")
            }
            .buttonStyle(.sumiPressable)
            .help("Close the reader")

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.sumiHeading(size: 13, weight: .semibold))
                    .foregroundColor(SumiTheme.foreground)
                    .lineLimit(1)
                Text(chapterTitle)
                    .sumiTabularMono(size: 11.5)
                    .foregroundColor(SumiTheme.muted)
                    .lineLimit(1)
            }
        }
    }

    private var modeToggle: some View {
        SumiSlashToggle([(false, "Paged"), (true, "Scroll")], selection: readingMode == .webtoon) { scroll in
            readingMode = scroll ? .webtoon : lastPagedMode
        }
    }

    private var barControls: some View {
        HStack(spacing: 14) {
            modeToggle
            // Gaps only exist in the scroll column; paged modes draw one
            // page or one spread at a time.
            if readingMode == .webtoon {
                SumiSlashToggle([(false, "No gaps"), (true, "Gaps between pages")], selection: pageGaps) {
                    pageGaps = $0
                }
            }

            // macOS only: on the phone the reader already fills the screen,
            // and the button rendered with an empty action.
            #if os(macOS)
            Button(action: {
                if let window = NSApp.keyWindow ?? NSApp.mainWindow { FullScreenGuard.toggle(on: window) }
            }) {
                barGlyph("arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.sumiPressable)
            .help("Full screen")
            #endif

            settingsButton
        }
    }

    private var settingsButton: some View {
        SumiOutlineButton("Aa") { showSettings = true }
            .help("Reader settings")
            .sumiPopover(isPresented: $showSettings, arrowEdge: .bottom) {
                settingsPopover
            }
    }

    /// Page layout, direction and the cover offset: the choices that sat in
    /// the top bar beside the mode words, moved here so the bar holds only
    /// the two a reader changes while reading.
    private var settingsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            if readingMode != .webtoon {
                settingsRow("Pages") {
                    SumiSlashToggle([(ReadingMode.single, "Single"), (.double, "Double")], selection: readingMode) {
                        readingMode = $0
                    }
                }
            }
            #if os(iOS)
            // The phone's top bar has no room for the gaps words.
            if readingMode == .webtoon {
                settingsRow("Gaps") {
                    SumiSlashToggle([(false, "None"), (true, "Between pages")], selection: pageGaps) {
                        pageGaps = $0
                    }
                }
            }
            #endif
            settingsRow("Direction") {
                SumiSlashToggle([(ReadingDirection.rtl, "Right to left"), (.ltr, "Left to right")], selection: readingDirection) {
                    readingDirection = $0
                }
            }
            // Only meaningful while pages are being paired, and a choice that
            // changes nothing visible is worse than an absent one.
            if readingMode == .double {
                settingsRow("First page") {
                    SumiSlashToggle([(false, "Paired"), (true, "Alone")], selection: offsetCover) {
                        offsetCover = $0
                    }
                }
                .help("Show the first page alone so the spreads after it match the printed pairing.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: 320, alignment: .leading)
        #if os(iOS)
        .presentationCompactAdaptation(.popover)
        #endif
    }

    private func settingsRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundColor(SumiTheme.foreground)
            Spacer(minLength: 12)
            control()
        }
    }

    private func barGlyph(_ systemName: String, isOn: Bool = false) -> some View {
        Image(anicat: systemName)
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(isOn ? SumiTheme.indigo : SumiTheme.foreground.opacity(0.8))
            .frame(width: Self.glyphHit, height: Self.glyphHit)
            .contentShape(Rectangle())
    }

    /// 28pt is a pointer target; on the phone the reader's close button
    /// needs a thumb's 44.
    #if os(iOS)
    private static let glyphHit: CGFloat = 44
    #else
    private static let glyphHit: CGFloat = 28
    #endif

    /// Names both pages of a spread rather than only its first: "Page 11 of 40"
    /// while pages 11 and 12 are on screen is a readout that disagrees with
    /// what the reader can see.
    private var pageReadout: String {
        let total = max(pageURLs.count, 1)
        let pages = visiblePages
        guard let first = pages.first else { return "Page 1 of \(total)" }
        if let last = pages.last, last != first {
            return "Pages \(first + 1)-\(last + 1) of \(total)"
        }
        return "Page \(first + 1) of \(total)"
    }

    /// A page bar under the readout: drag or click to jump. The readout
    /// alone said where the reader was and offered no way to move except
    /// one page at a time, so a re-read of one scene forty pages back was
    /// forty key presses.
    ///
    /// Runs the reading direction: right-to-left manga fills from the right,
    /// so the bar's motion matches the pages'.
    private var pageScrubber: some View {
        let total = max(pageURLs.count, 1)
        let fraction = Double(visiblePages.last ?? currentPageIndex) + 1
        let rtl = readingDirection == .rtl && readingMode != .webtoon
        return GeometryReader { geo in
            ZStack(alignment: rtl ? .trailing : .leading) {
                Rectangle()
                    .fill(SumiTheme.foregroundWash)
                Rectangle()
                    .fill(SumiTheme.indigo)
                    .frame(width: geo.size.width * CGFloat(fraction / Double(total)))
            }
            .frame(height: 2)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            // `DragGesture` is not in the tvOS SDK; the bar is read-only
            // there and the remote turns pages.
            #if !os(tvOS)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        var x = value.location.x / max(geo.size.width, 1)
                        if rtl { x = 1 - x }
                        let page = min(max(Int((x * Double(total)).rounded(.down)), 0), total - 1)
                        jump(to: page)
                    }
            )
            #endif
        }
        .frame(height: 16)
    }

    /// Opens `page` directly. In `.double` it lands on the spread holding
    /// the page; in `.webtoon` the column scrolls there (see `webtoonView`).
    private func jump(to page: Int) {
        var target = page
        if readingMode == .double {
            let spreads = currentSpreads
            if !spreads.isEmpty {
                target = spreads[Self.spreadIndex(containing: page, spreads: spreads)][0]
            }
        }
        guard target != currentPageIndex else { return }
        lastTurnWasForward = target > currentPageIndex
        withAnimation(pageAnimation) { currentPageIndex = target }
        if readingMode == .webtoon { webtoonPosition.scrollTo(id: target, anchor: .top) }
        onPageChanged(target)
        noteReadingPosition(target)
    }

    // MARK: - Bottom Bar
    private var bottomBar: some View {
        Group {
            #if os(iOS)
            VStack(spacing: 8) {
                pageScrubber
                HStack {
                    pageReadoutText
                    Spacer()
                    modeToggle
                }
                HStack {
                    chapterButton("Previous chapter", action: onPrevChapter, color: SumiTheme.foreground)
                    Spacer()
                    chapterButton("Next chapter", action: onNextChapter, color: SumiTheme.indigo)
                }
            }
            #else
            HStack(spacing: 14) {
                pageReadoutText
                pageScrubber
                chapterButton("Previous chapter", action: onPrevChapter, color: SumiTheme.foreground)
                chapterButton("Next chapter", action: onNextChapter, color: SumiTheme.indigo)
            }
            #endif
        }
        .padding(.horizontal, SumiTheme.spaceMd)
        .padding(.vertical, 8)
        .background(SumiTheme.background.opacity(0.95).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { hairline }
    }

    private var pageReadoutText: some View {
        Text(pageReadout)
            .sumiTabularMono(size: 11.5)
            .foregroundColor(SumiTheme.muted)
            .fixedSize()
    }

    private func chapterButton(_ label: String, action: @escaping () -> Void, color: Color) -> some View {
        Button(action: action) {
            Text(label)
                .sumiTabularMono(size: 11.5, weight: .medium)
                .foregroundColor(color)
                .fixedSize()
        }
        .buttonStyle(.sumiPressable)
    }
}

// MARK: - Page image

/// A manga page drawn through `ImageDecodeCache`, the same loader as every
/// poster in the app, instead of `AsyncImage`. `AsyncImage` decoded each
/// page at full resolution (1600 to 3000px tall) on every appearance, kept
/// nothing between appearances and shared nothing with a prefetch, so each
/// turn was a cold fetch plus a full decode and the reader stuttered on it.
///
/// Not `CachedAsyncImage` itself because the webtoon column distinguishes a
/// page that failed (a short warning block) from one still loading (a tall
/// spinner block), and that view has only the two-case content/placeholder
/// shape. A failure is not cached, so a page that scrolls away and back is
/// retried, which is what `AsyncImage` did too.
private struct ReaderPageImage<Placeholder: View, Failure: View>: View {
    private enum Phase {
        case loading
        case loaded(CGImage)
        case failed
    }

    let url: URL
    let fit: ImageFit
    /// The decoded pixel size, which is where the reader learns a page's
    /// aspect. A decode is aspect-fitted into the box, so the ratio is the
    /// source's even though the size is not.
    let onDecoded: (CGSize) -> Void
    @ViewBuilder let placeholder: () -> Placeholder
    @ViewBuilder let failure: () -> Failure

    @State private var phase: Phase

    init(
        url: URL,
        fit: ImageFit,
        onDecoded: @escaping (CGSize) -> Void = { _ in },
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder failure: @escaping () -> Failure
    ) {
        self.url = url
        self.fit = fit
        self.onDecoded = onDecoded
        self.placeholder = placeholder
        self.failure = failure
        // Synchronous cache check at construction, as `CachedAsyncImage`
        // does: a prefetched page must render on the first frame after the
        // turn, and going through `.task` first shows the placeholder for a
        // frame, which reads as the very flicker the prefetch exists to remove.
        // Only reached when the view is built fresh, which is why the paged
        // views key each page on its URL.
        if let cached = ImageDecodeCache.shared.cachedImage(for: url, fit: fit) {
            self._phase = State(initialValue: .loaded(cached))
        } else {
            self._phase = State(initialValue: .loading)
        }
    }

    private struct LoadKey: Hashable {
        let url: URL
        let fit: ImageFit
    }

    /// `Phase` holds a `CGImage`, which is not `Equatable`, so the size is
    /// pulled out into something `onChange` can compare.
    private struct LoadedSize: Equatable {
        let size: CGSize?

        init(phase: Phase) {
            if case .loaded(let image) = phase {
                size = CGSize(width: image.width, height: image.height)
            } else {
                size = nil
            }
        }
    }

    var body: some View {
        Group {
            switch phase {
            case .loaded(let cgImage):
                Image(decorative: cgImage, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            case .loading:
                placeholder()
            case .failed:
                failure()
            }
        }
        // Reported from here rather than from the init's cache hit: a `View`
        // init runs during a body evaluation, and writing the reader's state
        // from one is the "Modifying state during view update" trap.
        .onChange(of: LoadedSize(phase: phase), initial: true) { _, loaded in
            if let size = loaded.size { onDecoded(size) }
        }
        .task(id: LoadKey(url: url, fit: fit)) {
            if let cached = ImageDecodeCache.shared.cachedImage(for: url, fit: fit) {
                if case .loaded(let current) = phase, current === cached { return }
                phase = .loaded(cached)
                return
            }
            let image = await ImageDecodeCache.shared.image(for: url, fit: fit)
            // The task is cancelled when the row leaves the LazyVStack or the
            // fit changes; writing a stale result would overwrite the newer
            // fit's decode with the old one.
            guard !Task.isCancelled else { return }
            if let image {
                phase = .loaded(image)
            } else if case .loaded = phase {
                // A re-fit that failed keeps the previous decode on screen
                // rather than replacing a readable page with a warning block.
            } else {
                phase = .failed
            }
        }
    }
}

// MARK: - Zoom and pan

@Observable
@MainActor
final class ZoomPan {
    var live: CGFloat = 1
    var offset: CGSize = .zero
    var start: CGSize = .zero
}

/// The one reader of `ZoomPan`'s per-frame values; see `zoomPan`.
private struct ZoomPanTransform: ViewModifier {
    let state: ZoomPan
    let finalZoom: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(state.live * finalZoom)
            .offset(state.offset)
    }
}

// MARK: - Prefetcher

/// Owns the reader's one outstanding prefetch window. A new window cancels
/// the old task so pages the reader has moved past are never started; the
/// fetches already in flight are shared through the decode cache and finish
/// on their own. `cancel()` on close drops the last window with the reader.
///
/// Sequential, one page at a time, for the reason `ImageDecodeCache.prefetch`
/// gives: three concurrent page fetches share the connection with the page the
/// reader is waiting on. This drives the loop itself rather than calling that
/// helper only so each page's decoded size can be reported as it lands — which
/// is how a wide page is discovered before its spread is reached instead of
/// when it is drawn. The loop awaits and does no work of its own; the fetch and
/// the decode still run detached, at `.utility`, behind anything visible.
@MainActor
final class PagePrefetcher {
    private var task: Task<Void, Never>?

    func replace(urls: [URL], fit: ImageFit, onDecoded: @escaping (URL, CGSize) -> Void) {
        task?.cancel()
        guard !urls.isEmpty else {
            task = nil
            return
        }
        task = Task {
            for url in urls {
                guard !Task.isCancelled else { return }
                guard let image = await ImageDecodeCache.shared.image(for: url, fit: fit, priority: .utility)
                else { continue }
                guard !Task.isCancelled else { return }
                onDecoded(url, CGSize(width: image.width, height: image.height))
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

// MARK: - Trackpad swipe

/// Horizontal two-finger trackpad swipe as a page turn.
///
/// A swipe over a view that does not scroll arrives as `.scrollWheel` events,
/// never as a `DragGesture` — SwiftUI's drag wants a pressed pointer — so a
/// flick over the paged modes did nothing at all. The deltas are accumulated
/// against a threshold and the momentum tail is dropped: one flick delivers
/// dozens of events and then coasts, and acting on each of them turned five
/// spreads on a single swipe.
@MainActor
final class TrackpadSwipeMonitor {
    /// Points of horizontal travel a turn costs. Low enough for a flick, high
    /// enough that the sideways drift in a two-finger vertical scroll does not
    /// reach it.
    static let threshold: CGFloat = 40

    private var monitor: Any?
    private var accumulated: CGFloat = 0

    func start(_ onSwipe: @escaping (Bool) -> Void) {
        stop()
        #if os(macOS)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            // The coast after the fingers lift. Reading it turns pages the
            // reader has already stopped asking for.
            guard event.momentumPhase.isEmpty else { return event }
            if event.phase.contains(.began) { self.accumulated = 0 }
            // A vertical scroll is not this gesture's business, and the reader
            // pinches and scrolls with the same two fingers.
            guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else { return event }
            self.accumulated += event.scrollingDeltaX
            if abs(self.accumulated) >= Self.threshold {
                onSwipe(self.accumulated > 0)
                self.accumulated = 0
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) { self.accumulated = 0 }
            return nil
        }
        #endif
    }

    func stop() {
        #if os(macOS)
        if let monitor { NSEvent.removeMonitor(monitor) }
        #endif
        monitor = nil
        accumulated = 0
    }
}
