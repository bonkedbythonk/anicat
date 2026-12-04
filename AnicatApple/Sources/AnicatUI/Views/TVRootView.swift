#if os(tvOS)
import SwiftUI

/// The Apple TV root, in place of `RootView`'s sidebar rail and the phone's
/// `RootTabView`.
///
/// Neither of those survives the trip. The Mac root assumes a pointer (hover
/// reveals, a 200pt rail of ten sections, a command palette); the phone
/// root assumes a thumb (pull to refresh, a drag-to-scrub player, a remote
/// control sheet for driving a Mac). A television has a Siri Remote and a
/// viewer three metres away: everything is reached by moving focus, text
/// entry is a chore, and the one thing the screen is for is playing video
/// at full size. So this is the phone's shape -- Up Next, Library, Search,
/// Settings -- rebuilt around focus, with posters the size the room needs.
///
/// Anime and cinema only. Manga, light novels, Schedule, Stats and History
/// are absent rather than hidden: a reader on a TV is not a thing anyone
/// asked for, and the rest need a touch or pointer layout first.
public struct TVRootView: View {
    @Bindable var model: AppModel

    public init(model: AppModel) {
        self.model = model
        // Before the TabView exists: the appearance proxy styles bars made
        // after it is set, not the one already on screen.
        TVTabBarStyle.apply()
    }

    enum Tab: Hashable {
        case upNext, library, search, settings
    }

    @State private var tab: Tab = .upNext
    /// Which tab the open detail page belongs to, if any. See
    /// `RootTabView.detailOwner` for why this is an owner and not a flag:
    /// switching tabs must not read as a dismissal on the tab being left.
    @State private var detailOwner: Tab?
    @Environment(\.scenePhase) private var scenePhase
    /// Set on the way into the background, so the wake-up work runs once
    /// per real sleep and not after every pass through inactive.
    @State private var wasInBackground = false
    // Observed so a skin picked in Settings recolours the tab words now.
    @State private var store = ThemeStore.shared

    public var body: some View {
        ZStack {
            TabView(selection: $tab) {
                UpNextTab(model: model, showDetail: scoped(to: .upNext))
                    .sumiArrivalScope()
                    .tabItem { Text("Up Next") }
                    .tag(Tab.upNext)

                LibraryTab(model: model, showDetail: scoped(to: .library))
                    .sumiArrivalScope()
                    .tabItem { Text("Library") }
                    .tag(Tab.library)

                SearchTab(model: model, showDetail: scoped(to: .search))
                    .sumiArrivalScope()
                    .tabItem { Text("Search") }
                    .tag(Tab.search)

                NavigationStack {
                    TVSettingsView(model: model)
                }
                .sumiArrivalScope()
                .tabItem { Text("Settings") }
                .tag(Tab.settings)
            }
            // While the player is up, nothing under it may take focus: the
            // tab bar sits at the top of the screen and a stray swipe up
            // would land on it, behind the picture, and start switching
            // tabs under a playing episode.
            .disabled(model.activeStreamURL != nil || model.resolveStartedAt != nil
                      || model.isPersonPageOpen || model.openCinemaPersonId != nil)
            // Gone under the loading screen as well: mid-crossfade into the
            // player the detail page showed through both.
            .opacity(model.activeStreamURL != nil || model.resolveStartedAt != nil ? 0 : 1)

            // A character, voice actor or studio, over whatever page opened
            // it and under the player. Outside the TabView for the same
            // reason the player is: one mount, not one per tab.
            if model.isPersonPageOpen {
                TVPersonView(model: model)
                    .transition(.opacity)
                    .zIndex(20)
            }

            if let personId = model.openCinemaPersonId {
                TVCinemaPersonView(model: model, personId: personId)
                    .transition(.opacity)
                    .zIndex(21)
            }

            // One call site, outside the TabView, and not inside an `if` per
            // tab: `MpvSurface`'s dismantle path stops playback, so a player
            // mounted per tab would be torn down by a tab switch. Same rule
            // as `RootView` and `RootTabView`.
            if let streamURL = model.activeStreamURL {
                TVPlayerView(
                    controller: model.playerController,
                    streamURL: streamURL,
                    onClose: {
                        withAnimation(.smooth) { model.stopPlayback() }
                    }
                )
                .ignoresSafeArea()
                .transition(.opacity)
                .zIndex(30)
            }

            // A fresh play, or the next episode, loads on the player's own
            // black screen, laid out like its buffering view so the hand-off
            // to it does not show.
            // The card that slid up over the detail page here looked "so out
            // of place" to the owner.
            if model.resolveStartedAt != nil, model.activeStreamURL == nil || model.resolveChangesEpisode {
                TVResolvingScreen(
                    controller: model.playerController,
                    episodeTitle: model.playbackEpisodes
                        .first { $0.number == model.playerController.episodeNumber }?.title ?? "",
                    onCancel: { model.cancelResolve() }
                )
                .transition(.opacity)
                .zIndex(40)
            }

            // A release or Sub/Dub switch of the playing episode keeps the
            // card, with a Cancel that can take focus: Back on the player
            // would close the episode, not the switch.
            if let startedAt = model.resolveStartedAt, model.activeStreamURL != nil, !model.resolveChangesEpisode {
                VStack {
                    Spacer()
                    TVResolvingCard(startedAt: startedAt, status: model.playerController.resolveStatus) {
                        model.cancelResolve()
                    }
                    .padding(.bottom, 60)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(40)
            }

            // What a failed play has to say. The desktop shows this as a
            // banner and the detail page shows its own fetch failure; a
            // resolve that found nothing had no voice on the TV at all,
            // so Play looked dead and a two-minute search ended in the
            // card silently going away. Not shown over the detail page's
            // own message for a title that never loaded.
            if let message = model.errorMessage,
               model.resolveStartedAt == nil,
               model.activeStreamURL == nil,
               !(model.selectedMediaDetails == nil && detailOwner != nil) {
                VStack {
                    Spacer()
                    TVErrorCard(message: message, retry: model.errorRetryAction) {
                        model.errorMessage = nil
                        model.errorRetryAction = nil
                    }
                    .padding(.bottom, 60)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(40)
            }
        }
        .animation(.snappy, value: model.resolveStartedAt)
        .animation(.snappy, value: model.errorMessage != nil)
        .animation(.smooth, value: model.activeStreamURL)
        .animation(.sumi(.page), value: model.personPageStack.count)
        .background(SumiTheme.background.ignoresSafeArea())
        // A deep link straight to `openDetail` has no tab that claimed it;
        // the visible one takes the page. `detailOwner == nil` so it does
        // not steal a page a press has already opened elsewhere.
        .onChange(of: model.selectedMediaDetails?.id) { _, id in
            guard id != nil, detailOwner == nil else { return }
            // Settings has no detail page to show it on, and it is where the
            // TV sits right after pairing a phone, so a title sent from that
            // phone landed nowhere.
            if tab == .settings { tab = .upNext }
            detailOwner = tab
        }
        // On the root rather than on a tab: a phone asking to pair while an
        // episode plays has to be answered over the player. Dismissing is a
        // refusal, as on the Mac, so the phone is not left waiting.
        .alert(
            "Allow \(RemoteHost.shared.pendingPairing?.deviceName ?? "this iPhone") to control Anicat?",
            isPresented: Binding(
                get: { RemoteHost.shared.pendingPairing != nil },
                set: { presented in
                    if !presented { RemoteHost.shared.answerPairing(approved: false) }
                }
            )
        ) {
            Button("Allow") { RemoteHost.shared.answerPairing(approved: true) }
            Button("Don't Allow", role: .cancel) { RemoteHost.shared.answerPairing(approved: false) }
        } message: {
            Text("It can play, pause, seek, change episodes and send titles to this Apple TV. Asked once per iPhone; forget them in Settings.")
        }
        // tvOS suspends the app soon after it leaves the screen, and a
        // listener held across that is not one to trust, so the TV stops
        // announcing itself on the way out and starts again on the way back.
        // A suspended TV cannot be reached either way.
        // Every skin and its light side is its own palette id.
        .onChange(of: store.palette.id) { _, _ in TVTabBarStyle.apply() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                BonjourDiscovery.shared.stopAdvertising()
                wasInBackground = true
                // Paused on the way out: the TV target keeps audio running in
                // the background, so an episode left playing when the box
                // slept could go on unseen past 85%, be marked watched and
                // roll into the next one. The pause also writes the position.
                // pause(), never a toggle: on a stale isPlaying a toggle
                // starts the episode in the background instead.
                if model.activeStreamURL != nil { model.playerController.pause() }
            case .active:
                model.applyLanSharingSetting(AppModel.isLanSharingEnabled)
                // Only back from the background: Control Center and Siri
                // pass through inactive and need none of this. A flag, not
                // the old phase: waking goes background, inactive, active.
                guard wasInBackground else { break }
                wasInBackground = false
                // Peers and sockets do not survive a night's sleep; the
                // phone's foreground path does the same two things.
                model.warmEngineAfterResume()
                model.refreshListsOnForeground()
                // Back on the paused frame with the controls up, so Play is
                // one press away.
                if model.activeStreamURL != nil { model.playerController.showControlsBriefly() }
            default: break
            }
        }
    }

    private func scoped(to owner: Tab) -> Binding<Bool> {
        Binding(
            get: { detailOwner == owner },
            set: { presented in
                if presented {
                    detailOwner = owner
                } else if detailOwner == owner {
                    detailOwner = nil
                }
            }
        )
    }
}

// MARK: - Metrics

/// The sizes the television layout is drawn at. A 1920x1080 point canvas
/// viewed from across a room: posters four times the phone's area, type at
/// least 24pt, and gutters wide enough that the focus lift on one card
/// never covers its neighbour.
enum TVMetrics {
    static let posterWidth: CGFloat = 220
    static let posterHeight: CGFloat = 330
    static let thumbWidth: CGFloat = 320
    static let thumbHeight: CGFloat = 180
    /// The episode row's cards: half again a detail-page thumb, so the next
    /// episode reads as the thing to press from across the room.
    static let queueWidth: CGFloat = 480
    static let queueHeight: CGFloat = 270
    static let gutter: CGFloat = 80
    static let shelfSpacing: CGFloat = 40
    static let rowSpacing: CGFloat = 56
    /// Between a focusable card and the title under it. The focus lift grows
    /// the card past its frame, and at 12pt it covered the first line of the
    /// title it was lifting.
    static let cardTitleGap: CGFloat = 28
    /// What a card shows until its picture arrives. `SumiTheme.card` is
    /// #0B0A09 on OLED, which on a true-black ground is no card at all: a row
    /// with one image still loading read as a gap.
    static var placeholder: Color { SumiTheme.foreground.opacity(0.08) }
}

// MARK: - Mode toggle

/// Anime or cinema, in the header of the three browsing tabs. Hidden when
/// the engine has no TMDB access, same as on the phone.
private struct ModeToggle: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.cinemaAvailable {
            // Words, as on the Mac and the phone: the chosen one in the
            // foreground colour, the other muted. The stock segmented
            // control read as a box floating over the hero.
            // The pill's own padding keeps the words apart.
            HStack(spacing: 12) {
                word("Anime", .anime)
                Text("/")
                    .font(.system(size: 28))
                    .foregroundStyle(SumiTheme.muted)
                word("Films & TV", .cinema)
            }
        }
    }

    private func word(_ title: String, _ mode: AppModel.AppMode) -> some View {
        Button { model.setAppMode(mode) } label: {
            Word(title: title, isOn: model.appMode == mode)
        }
        // `.plain` with its lift switched off and a small pill drawn by the
        // label. The lift put the word on tvOS's white platter, which the
        // owner found too big for a two-word switch. `.borderless` drew
        // nothing, and both a custom `ButtonStyle` and plain focusable text
        // left the words unreachable: up from Resume went to the tab bar.
        .buttonStyle(.plain)
        .hoverEffectDisabled()
        .focusEffectDisabled()
    }

    private struct Word: View {
        let title: String
        let isOn: Bool
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            Text(title)
                .font(.system(size: 28, weight: isOn ? .semibold : .regular))
                .foregroundStyle(isFocused ? SumiTheme.background : (isOn ? SumiTheme.foreground : SumiTheme.muted))
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Capsule().fill(isFocused ? SumiTheme.foreground : .clear))
                .scaleEffect(isFocused ? 1.05 : 1)
                .animation(.easeOut(duration: 0.15), value: isFocused)
        }
    }
}

private struct TabHeader: View {
    let title: String
    var model: AppModel?

    var body: some View {
        // The switch under the title, on the left, as over the anime hero.
        // At the far right of the title row no press reached it, up from
        // the shelves or down from the tab bar.
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.sumiHeading(size: 46, weight: .bold))
                .foregroundStyle(SumiTheme.foreground)
            if let model {
                ModeToggle(model: model)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, TVMetrics.gutter)
        .padding(.top, 8)
    }
}

// MARK: - Detail push

/// Pushes `TVDetailView` when this tab asks for a title. The flag is set at
/// press time, not when the fetch lands, so the push is immediate and the
/// page shows its own spinner while AniList answers.
private struct DetailPush: ViewModifier {
    @Bindable var model: AppModel
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content
            .navigationDestination(isPresented: $isPresented) {
                TVDetailView(model: model)
            }
            .onChange(of: isPresented) { _, presented in
                if !presented { model.closeDetail() }
            }
    }
}

// MARK: - Up Next

private struct UpNextTab: View {
    @Bindable var model: AppModel
    @Binding var showDetail: Bool
    /// What focus last rested on below the hero; nil puts the hero's own
    /// picture back.
    @State private var focusedBackdrop: TVBackdropSource?
    /// Banner and synopsis per hero slide. The queue only knows a banner for
    /// a title this TV has opened before, so on a fresh install every hero
    /// was a blurred cover; and nothing on the shelves carries a synopsis.
    @State private var slideInfo: [Int64: SlideInfo] = [:]
    @State private var slideIndex = 0
    @State private var heroFocused = false
    /// Each queue title's next-episode still and time left; nil until read.
    @State private var resume: [Int64: UpNextResume]?

    private struct SlideInfo {
        var banner: URL?
        var synopsis: String?
    }

    var body: some View {
        NavigationStack {
            ZStack {
                TVBackdrop(source: model.appMode == .cinema ? nil : (focusedBackdrop ?? heroBackdrop))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: TVMetrics.rowSpacing) {
                        if model.appMode == .cinema {
                            TabHeader(title: "Up Next", model: model)
                            cinemaBody
                        } else {
                            animeBody
                        }
                    }
                    .padding(.vertical, 24)
                }
                .scrollClipDisabled()
            }
            .modifier(DetailPush(model: model, isPresented: $showDetail))
            .task(id: hero?.id) { await fetchSlideInfo() }
            .task(id: "\(heroFocused)|\(slides.count)") { await rotate() }
            // Keyed on the episode, and on what is playing: finishing one
            // moves the title to the next episode, and closing the player
            // has to drop the time left the card showed before it opened.
            .task(id: "\(model.upNextItems.map { "\($0.id):\($0.nextEpisodeOrChapter)" })|\(model.currentPlaybackCatalogId ?? 0):\(model.currentPlaybackEpisode ?? 0)") {
                let entries = model.upNextItems.filter { $0.unit == "EP" }
                let engine = model.engine
                resume = await Task.detached(priority: .utility) {
                    UpNextResume.lookUp(entries, engine: engine)
                }.value
            }
        }
    }

    // MARK: Showcase

    private var heroBackdrop: TVBackdropSource? {
        guard let hero else { return nil }
        return TVBackdropSource(banner: hero.banner ?? slideInfo[hero.id]?.banner, cover: hero.cover)
    }

    /// The shown slide and the next, so a step lands on a slide that already
    /// has its picture. Not every slide at once: AniList's degraded window
    /// is 30 requests a minute, and five detail fetches per launch spent a
    /// sixth of it on titles nobody may page to. A failed fetch is not
    /// retried until the next launch.
    private func fetchSlideInfo() async {
        guard let engine = model.engine, !slides.isEmpty else { return }
        let ids = [slideIndex, slideIndex + 1].map { slides[$0 % slides.count].id }
        for id in ids where slideInfo[id] == nil {
            // The cached banner paints at once; the fetch adds the synopsis.
            var info = SlideInfo(banner: DetailCache.peekBanner(id: id, isManga: false))
            slideInfo[id] = info
            guard let detail = try? await engine.mediaDetail(catalogId: id, isManga: false) else { continue }
            info.banner = detail.bannerImage.flatMap(URL.init(string:)) ?? info.banner
            info.synopsis = detail.synopsis
            slideInfo[id] = info
        }
    }

    /// Turns the carousel every eight seconds while no hero button has
    /// focus. Under Reduce Motion it only moves when the viewer steps it.
    private func rotate() async {
        guard !heroFocused, slides.count > 1, !MotionPolicy.reduce else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            step(1)
        }
    }

    private func step(_ delta: Int) {
        guard !slides.isEmpty else { return }
        withAnimation(.sumi(.page)) {
            slideIndex = (slideIndex + delta + slides.count) % slides.count
        }
    }

    /// One slide of the hero.
    private struct Hero {
        let id: Int64
        let banner: URL?
        let cover: URL?
        let eyebrow: String
        let title: String
        let meta: String
        let primaryLabel: String
        let play: () -> Void
        let details: () -> Void
    }

    /// Up to five: queue entries with an episode to play, then the top of
    /// Trending to fill the rest (all of it when signed out or caught up).
    private var slides: [Hero] {
        let queue = model.upNextItems.filter { $0.unit == "EP" && !$0.isAwaitingEpisode }.prefix(5)
        var heroes = queue.map { entry in
            var meta = entry.countLabel
            if let ago = entry.watchedTimeAgo { meta += " \u{00B7} \(ago)" }
            return Hero(
                id: entry.id,
                banner: entry.bannerURL,
                cover: entry.thumbnailURL,
                eyebrow: "Continue watching",
                title: entry.title,
                meta: meta,
                // `progressPercent` is episodes watched over the season, not
                // the place inside this one: it said Resume on an episode
                // never started.
                primaryLabel: "\(resume?[entry.id]?.secondsLeft != nil ? "Resume" : "Play") Ep \(entry.nextEpisodeOrChapter)",
                play: {
                    playFromShelf(
                        model: model,
                        catalogId: entry.id,
                        episode: entry.nextEpisodeOrChapter,
                        title: entry.title,
                        coverURL: entry.thumbnailURL
                    )
                },
                details: { open(entry.id, entry.title, entry.thumbnailURL, false) }
            )
        }
        let queued = Set(heroes.map(\.id))
        for item in model.trendingItems where heroes.count < 5 && !item.isManga && !queued.contains(item.id) {
            heroes.append(Hero(
                id: item.id,
                banner: nil,
                cover: item.coverImageURL,
                eyebrow: "Trending",
                title: item.title,
                meta: TVPosterCard.meta(for: item) ?? "",
                primaryLabel: "Play Ep 1",
                play: {
                    playFromShelf(model: model, catalogId: item.id, episode: 1, title: item.title, coverURL: item.coverImageURL)
                },
                details: { open(item) }
            ))
        }
        return heroes
    }

    private var hero: Hero? {
        let slides = slides
        return slides.isEmpty ? nil : slides[slideIndex % slides.count]
    }

    @ViewBuilder
    private var animeBody: some View {
        if let hero {
            TVShowcaseHero(
                eyebrow: hero.eyebrow,
                title: hero.title,
                meta: hero.meta,
                synopsis: slideInfo[hero.id]?.synopsis,
                primaryLabel: hero.primaryLabel,
                slideIndex: slideIndex % max(slides.count, 1),
                slideCount: slides.count,
                primary: hero.play,
                details: hero.details,
                onStep: step,
                onFocus: { focusedBackdrop = nil },
                isFocused: $heroFocused
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            // Top left, over the side of the backdrop the gradient darkens:
            // top right it sat on the brightest part of the banner, where
            // the muted word could not be read.
            .overlay(alignment: .topLeading) {
                ModeToggle(model: model).padding(.horizontal, TVMetrics.gutter)
            }
        } else {
            TabHeader(title: "Up Next", model: model)
        }

        if !model.upNextItems.isEmpty {
            EpisodeQueueShelf(model: model, resume: resume ?? [:], onOpen: open, onFocus: focusQueueEntry)
        }

        AiringWeekShelf(items: model.scheduleItems, onOpen: { item in
            open(item.id, item.title, item.coverImageURL, false)
        })

        TVPosterShelf(title: "Because You Watched", items: model.becauseYouWatched, onOpen: open, onFocus: focusItem)
        TVPosterShelf(title: "This Season", items: model.seasonalItems, onOpen: open, onFocus: focusItem)
        TVPosterShelf(title: "Trending", items: model.trendingItems, onOpen: open, onFocus: focusItem)
        TVPosterShelf(title: "Planning", items: model.planningItems, onOpen: open, onFocus: focusItem)

        if model.upNextItems.isEmpty && model.trendingItems.isEmpty {
            if model.isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 120)
            } else {
                TVEmptyHint(
                    title: "Nothing in progress",
                    detail: "Titles you are watching on AniList show up here."
                )
            }
        }
    }

    private func focusQueueEntry(_ entry: UpNextQueueView.QueueEntry) {
        focusedBackdrop = TVBackdropSource(banner: entry.bannerURL, cover: entry.thumbnailURL)
    }

    private func focusItem(_ item: MediaCard.Item) {
        focusedBackdrop = TVBackdropSource(banner: nil, cover: item.coverImageURL)
    }

    @ViewBuilder
    private var cinemaBody: some View {
        if !model.cinemaContinueWatching.isEmpty {
            TVPosterShelf(title: "Continue Watching", items: model.cinemaContinueWatching, onOpen: openCinema)
        }
        ForEach(model.cinemaShelves) { shelf in
            TVPosterShelf(title: shelf.title, items: shelf.items, onOpen: openCinema)
        }
        if let error = model.cinemaError, model.cinemaShelves.isEmpty {
            TVEmptyHint(title: "Films and TV unavailable", detail: TVCinema.message(error))
        } else if model.cinemaShelves.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 120)
        }
    }

    private func openCinema(_ item: MediaCard.Item) {
        showDetail = true
        Task { await model.openCinemaDetail(item) }
    }

    private func open(_ id: Int64, _ title: String, _ cover: URL?, _ isManga: Bool) {
        showDetail = true
        Task { await model.openDetail(id: id, title: title, coverURL: cover, isManga: isManga) }
    }

    private func open(_ item: MediaCard.Item) {
        open(item.id, item.title, item.coverImageURL, item.isManga)
    }
}

enum TVCinema {
    /// The engine's errors are Rust enum descriptions; the two a viewer can
    /// act on are worth saying plainly. Same table as the phone's.
    static func message(_ raw: String) -> String {
        if raw.contains("tmdb_unauthorized") {
            return "TMDB rejected the API key. Check it in Settings."
        }
        if raw.contains("tmdb_rate_limited") {
            return "TMDB is rate limiting this key. Try again shortly."
        }
        return raw
    }
}

/// The row under the hero: each title's next episode as a wide card, played
/// with one press. Chapters open the detail page instead, since there is no
/// reader on the TV. The title and episode sit under the card, not on it:
/// text inside a `.card` button blurs at the edges of the focus tilt.
private struct EpisodeQueueShelf: View {
    @Bindable var model: AppModel
    let resume: [Int64: UpNextResume]
    let onOpen: (Int64, String, URL?, Bool) -> Void
    let onFocus: (UpNextQueueView.QueueEntry) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            TVSectionHeader("Your next episodes")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: TVMetrics.shelfSpacing) {
                    ForEach(Array(model.upNextItems.enumerated()), id: \.element.id) { index, entry in
                        card(entry, resume: resume[entry.id])
                            .sumiSlideIn(order: index)
                    }
                }
                .padding(.horizontal, TVMetrics.gutter)
                // Room for the focus lift, which grows the card past its
                // frame and would otherwise be clipped by the scroll view.
                .padding(.vertical, 30)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }

    private func card(_ entry: UpNextQueueView.QueueEntry, resume: UpNextResume?) -> some View {
        VStack(alignment: .leading, spacing: TVMetrics.cardTitleGap) {
            Button {
                if entry.unit == "CH" {
                    onOpen(entry.id, entry.title, entry.thumbnailURL, true)
                } else {
                    playFromShelf(
                        model: model,
                        catalogId: entry.id,
                        episode: entry.nextEpisodeOrChapter,
                        title: entry.title,
                        coverURL: entry.thumbnailURL
                    )
                }
            } label: {
                ZStack(alignment: .bottomLeading) {
                    // The episode's own still when this TV has its page
                    // cached, then the show's banner, then the cover.
                    CachedAsyncImage(url: resume?.still ?? entry.bannerURL ?? entry.thumbnailURL, maxPixelSize: 960) { image in
                        image.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: {
                        TVMetrics.placeholder
                    }
                    .frame(width: TVMetrics.queueWidth, height: TVMetrics.queueHeight)
                    .clipped()

                    // The episode's own position only. `progressPercent` is
                    // the season's, which drew a bar on episodes not started.
                    let fraction = resume?.fraction ?? 0
                    if fraction > 0 {
                        Rectangle()
                            .fill(SumiTheme.indigo)
                            .frame(width: TVMetrics.queueWidth * fraction, height: 6)
                            .sumiGrow()
                    }
                }
                .frame(width: TVMetrics.queueWidth, height: TVMetrics.queueHeight)
            }
            .buttonStyle(.card)
            .tvOnFocus { onFocus(entry) }
            .accessibilityLabel(entry.title)

            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title)
                    .font(.sumiHeading(size: 24, weight: .medium))
                    .foregroundStyle(SumiTheme.foreground)
                    .lineLimit(1)
                meta(entry, resume: resume)
                    .font(.system(size: 20)).monospacedDigit()
                    .lineLimit(1)
            }
        }
        .frame(width: TVMetrics.queueWidth, alignment: .leading)
    }

    /// Time left beats "out": a started episode is the thing to finish.
    /// Rewatch rows are left out of "out" because `hasNewEpisode` is only
    /// progress < released, which every rewatch past episode one satisfies.
    @ViewBuilder
    private func meta(_ entry: UpNextQueueView.QueueEntry, resume: UpNextResume?) -> some View {
        let unit = entry.unit == "CH" ? "Ch" : entry.unit == "FILM" ? "Film" : "Ep"
        let label = entry.unit == "FILM" ? unit : "\(unit) \(entry.nextEpisodeOrChapter)"
        if let left = resume?.secondsLeft {
            Text("\(label) \u{00B7} \(max(1, left / 60)) min left")
                .foregroundStyle(SumiTheme.muted)
        } else if entry.hasNewEpisode && entry.isRewatch != true {
            Text("\(label) out")
                .fontWeight(.semibold)
                .foregroundStyle(SumiTheme.indigo)
        } else {
            Text(label)
                .foregroundStyle(SumiTheme.muted)
        }
    }
}

/// What airs in the next seven days from the viewer's own list, soonest
/// first. `scheduleItems` also carries Trending titles for the Mac's
/// schedule; those are left out here, where the row is about the shows
/// being followed.
private struct AiringWeekShelf: View {
    let items: [ScheduleView.ScheduleItem]
    let onOpen: (ScheduleView.ScheduleItem) -> Void

    private var week: [ScheduleView.ScheduleItem] {
        let now = Date().timeIntervalSince1970
        return items
            .filter { $0.isWatching && Double($0.airingAt) >= now && Double($0.airingAt) < now + 7 * 86_400 }
            .sorted { $0.airingAt < $1.airingAt }
    }

    var body: some View {
        let week = week
        if !week.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                TVSectionHeader("Airing this week")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: TVMetrics.shelfSpacing) {
                        ForEach(Array(week.enumerated()), id: \.element.id) { index, item in
                            card(item)
                                .sumiSlideIn(order: index)
                        }
                    }
                    .padding(.horizontal, TVMetrics.gutter)
                    .padding(.vertical, 30)
                }
                .scrollClipDisabled()
            }
            .focusSection()
        }
    }

    private func card(_ item: ScheduleView.ScheduleItem) -> some View {
        VStack(alignment: .leading, spacing: TVMetrics.cardTitleGap) {
            Button { onOpen(item) } label: {
                CachedAsyncImage(url: item.coverImageURL, maxPixelSize: 600, settles: true) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    TVMetrics.placeholder
                }
                .frame(width: TVMetrics.posterWidth, height: TVMetrics.posterHeight)
                .clipped()
            }
            .buttonStyle(.card)
            .accessibilityLabel(item.title)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.system(size: 22))
                    .foregroundStyle(SumiTheme.foreground)
                    .lineLimit(1)
                Text("\(Self.day(item.airingAt)) \(item.airingTimeText) \u{00B7} Ep \(item.episodeNumber)")
                    .font(.system(size: 18)).monospacedDigit()
                    .foregroundStyle(SumiTheme.muted)
                    .lineLimit(1)
            }
        }
        .frame(width: TVMetrics.posterWidth, alignment: .leading)
    }

    /// "Today", "Tomorrow", then the short weekday: the row never reaches
    /// past a week, so a date would only add digits.
    private static func day(_ airingAt: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(airingAt))
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInTomorrow(date) { return "Tomorrow" }
        return date.formatted(.dateTime.weekday(.abbreviated))
    }
}

// MARK: - Shelves and grids

/// A horizontal row of posters, each a `.card` button so the focus engine
/// lifts and tilts it the way every other tvOS app's do. The title sits
/// under the card rather than in it: text inside a parallax card blurs at
/// the tilt's edges.
struct TVPosterShelf: View {
    let title: String
    let items: [MediaCard.Item]
    let onOpen: (MediaCard.Item) -> Void
    /// Up Next's backdrop follows focus; the other tabs pass nothing.
    var onFocus: ((MediaCard.Item) -> Void)? = nil

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                TVSectionHeader(title)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: TVMetrics.shelfSpacing) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            TVPosterCard(item: item, onOpen: onOpen, onFocus: onFocus)
                                .sumiSlideIn(order: index)
                        }
                    }
                    .padding(.horizontal, TVMetrics.gutter)
                    .padding(.vertical, 30)
                }
                .scrollClipDisabled()
            }
            .focusSection()
        }
    }
}

struct TVPosterCard: View {
    let item: MediaCard.Item
    let onOpen: (MediaCard.Item) -> Void
    var onFocus: ((MediaCard.Item) -> Void)? = nil

    /// AniList scores are 0-100; the sheet shows them out of ten.
    static func meta(for item: MediaCard.Item) -> String? {
        var parts: [String] = []
        if let score = item.score, score > 0 {
            parts.append(String(format: "%.1f", Double(score) / 10))
        }
        // A film's one "episode" is not a count worth showing ("1 eps").
        if item.catalog != .tmdbMovie, let total = item.totalEpisodesOrChapters, total > 0 {
            parts.append("\(total) \(item.isManga ? "ch" : "eps")")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TVMetrics.cardTitleGap) {
            Button { onOpen(item) } label: {
                CachedAsyncImage(url: item.coverImageURL, maxPixelSize: 600, settles: true) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    TVMetrics.placeholder
                }
                .frame(width: TVMetrics.posterWidth, height: TVMetrics.posterHeight)
                .clipped()
            }
            .buttonStyle(.card)
            .tvOnFocus { onFocus?(item) }
            // The button's label is a picture; VoiceOver (and the UI
            // tests) need the title on it.
            .accessibilityLabel(item.title)

            Text(item.title)
                .font(.system(size: 22))
                .foregroundStyle(SumiTheme.foreground)
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
            if let meta = Self.meta(for: item) {
                Text(meta)
                    .font(.system(size: 18)).monospacedDigit()
                    .foregroundStyle(SumiTheme.muted)
                    .lineLimit(1)
            }
        }
        .frame(width: TVMetrics.posterWidth, alignment: .leading)
    }
}

struct TVPosterGrid: View {
    let items: [MediaCard.Item]
    let onOpen: (MediaCard.Item) -> Void

    private let columns = [GridItem(.adaptive(minimum: TVMetrics.posterWidth), spacing: TVMetrics.shelfSpacing)]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: TVMetrics.rowSpacing) {
            ForEach(items) { item in
                TVPosterCard(item: item, onOpen: onOpen)
            }
        }
        .padding(.horizontal, TVMetrics.gutter)
        .padding(.vertical, 30)
    }
}

struct TVSectionHeader: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(SumiTheme.foreground)
            .padding(.horizontal, TVMetrics.gutter)
    }
}

struct TVEmptyHint: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 10) {
            Text(title)
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(SumiTheme.foreground)
            Text(detail)
                .font(.system(size: 24))
                .foregroundStyle(SumiTheme.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 120)
        .padding(.top, 120)
    }
}

// MARK: - Library

private struct LibraryTab: View {
    @Bindable var model: AppModel
    @Binding var showDetail: Bool
    /// Survives relaunches; `AppModel.libraryStatus` resets every launch.
    @AppStorage("anicat_library_status") private var storedStatus = "CURRENT"

    private static let statuses: [(raw: String, label: String)] = [
        ("CURRENT", "Watching"),
        ("PLANNING", "Planning"),
        ("COMPLETED", "Completed"),
        ("REPEATING", "Rewatching"),
        ("PAUSED", "Paused"),
        ("DROPPED", "Dropped")
    ]

    private var currentLabel: String {
        Self.statuses.first { $0.raw == storedStatus }?.label ?? "Watching"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 32) {
                    TabHeader(title: "Library", model: model)

                    if model.appMode == .cinema {
                        cinemaStatusRow
                        if model.cinemaWatchlist.isEmpty {
                            TVEmptyHint(
                                title: "Nothing on this list",
                                detail: "Films and series you watch on this Apple TV land in Watching and Completed. Add others from their page."
                            )
                        } else {
                            countLine(model.cinemaWatchlist.count)
                            TVPosterGrid(items: model.cinemaWatchlist, onOpen: openCinema)
                        }
                    } else if !model.isSignedIn {
                        TVEmptyHint(
                            title: "No lists yet",
                            detail: "Connect AniList in Settings to see your library."
                        )
                    } else {
                        statusRow
                        if model.isLoading && model.libraryItems.isEmpty {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.top, 120)
                        } else if model.libraryItems.isEmpty {
                            TVEmptyHint(
                                title: "Nothing in \(currentLabel)",
                                detail: "Titles you move to this list on AniList show up here."
                            )
                        } else {
                            countLine(model.libraryItems.count)
                            TVPosterGrid(items: model.libraryItems, onOpen: open)
                        }
                    }
                }
                .padding(.vertical, 24)
            }
            .scrollClipDisabled()
            .background(SumiTheme.background)
            .modifier(DetailPush(model: model, isPresented: $showDetail))
        }
        .task {
            guard model.isSignedIn else { return }
            if model.libraryStatus != storedStatus || model.libraryItems.isEmpty {
                await model.loadLibrary(status: storedStatus)
            }
        }
        // Every time the page shows in Films & TV, not once: a film watched
        // or added since lands on the list, and nothing else reloads it.
        // Before this the page never loaded it at all and always read empty.
        .task(id: model.appMode) {
            if model.appMode == .cinema { await model.loadCinemaWatchlist() }
        }
        .onAppear {
            if model.appMode == .cinema { Task { await model.loadCinemaWatchlist() } }
        }
    }

    @ViewBuilder
    private func countLine(_ count: Int) -> some View {
        Text(count == 1 ? "1 title" : "\(count) titles")
            .font(.system(size: 18, weight: .semibold)).monospacedDigit()
            .foregroundStyle(SumiTheme.muted)
            .padding(.horizontal, TVMetrics.gutter)
    }

    /// The six statuses as a row of buttons rather than a menu: a menu on
    /// tvOS is a modal list that steals the screen, and six words fit the
    /// width with room to spare.
    @ViewBuilder
    /// The anime row's twin for the local film and series list.
    private var cinemaStatusRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 20) {
                ForEach(TVDetailView.cinemaStatuses, id: \.raw) { status in
                    Button {
                        model.cinemaWatchlistFilter = status.raw
                        Task { await model.loadCinemaWatchlist() }
                    } label: {
                        Text(status.label)
                            .font(.system(size: 24, weight: model.cinemaWatchlistFilter == status.raw ? .semibold : .regular))
                    }
                    .tint(model.cinemaWatchlistFilter == status.raw ? SumiTheme.indigo : nil)
                }
            }
            .padding(.horizontal, TVMetrics.gutter)
            .padding(.vertical, 20)
        }
        .scrollClipDisabled()
        .focusSection()
    }

    private var statusRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 20) {
                ForEach(Self.statuses, id: \.raw) { status in
                    Button {
                        storedStatus = status.raw
                        Task { await model.loadLibrary(status: status.raw) }
                    } label: {
                        Text(status.label)
                            .font(.system(size: 24, weight: storedStatus == status.raw ? .semibold : .regular))
                    }
                    .tint(storedStatus == status.raw ? SumiTheme.indigo : nil)
                }
            }
            .padding(.horizontal, TVMetrics.gutter)
            .padding(.vertical, 20)
        }
        .scrollClipDisabled()
        .focusSection()
    }

    private func openCinema(_ item: MediaCard.Item) {
        showDetail = true
        Task { await model.openCinemaDetail(item) }
    }

    private func open(_ item: MediaCard.Item) {
        showDetail = true
        Task {
            await model.openDetail(
                id: item.id, title: item.title,
                coverURL: item.coverImageURL, isManga: item.isManga
            )
        }
    }
}

// MARK: - Search

private struct SearchTab: View {
    @Bindable var model: AppModel
    @Binding var showDetail: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 32) {
                    if model.appMode == .cinema {
                        if model.cinemaSearchResults.isEmpty {
                            ForEach(model.cinemaShelves.prefix(2)) { shelf in
                                TVPosterShelf(title: shelf.title, items: shelf.items, onOpen: openCinema)
                            }
                        } else {
                            TVPosterGrid(items: model.cinemaSearchResults, onOpen: openCinema)
                        }
                    } else if model.searchResults.isEmpty {
                        TVPosterShelf(title: "Trending", items: model.trendingItems, onOpen: open)
                    } else {
                        TVPosterGrid(items: model.searchResults, onOpen: open)
                    }
                }
                .padding(.vertical, 24)
            }
            .scrollClipDisabled()
            .background(SumiTheme.background)
            // tvOS draws the search keyboard across the top of the tab and
            // the results underneath it; there is no field to place.
            // Bound to the model's own query, not a local copy: the cinema
            // search drops its results unless `model.searchQuery` still
            // matches the text it was asked for, so a private `@State`
            // here made every film search come back empty.
            .searchable(text: $model.searchQuery, prompt: model.appMode == .cinema ? "Search films and series" : "Search anime")
            // A request on every change. The TV keyboard has no submit key
            // (`onSubmit(of: .search)` never fires on tvOS), and the model
            // cancels the request in flight when a newer one starts, so the
            // grid's letter-by-letter typing costs nothing but bandwidth.
            .onChange(of: model.searchQuery) { _, query in
                runSearch(query)
            }
            .onChange(of: model.appMode) { _, _ in
                runSearch(model.searchQuery)
            }
            .modifier(DetailPush(model: model, isPresented: $showDetail))
        }
    }

    private func runSearch(_ query: String) {
        Task {
            if model.appMode == .cinema {
                await model.searchCinema(query)
            } else {
                await model.search(query: query)
            }
        }
    }

    private func openCinema(_ item: MediaCard.Item) {
        showDetail = true
        Task { await model.openCinemaDetail(item) }
    }

    private func open(_ item: MediaCard.Item) {
        showDetail = true
        Task {
            await model.openDetail(
                id: item.id, title: item.title,
                coverURL: item.coverImageURL, isManga: item.isManga
            )
        }
    }
}

// MARK: - Resolving screen

/// The wait before an episode's first frame: title, episode, spinner and
/// what the engine is doing, in the places `TVPlayerView`'s buffering view
/// puts them. Back cancels.
struct TVResolvingScreen: View {
    let controller: PlayerController
    let episodeTitle: String
    let onCancel: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 16) {
            Text(controller.title)
                .font(.sumiHeading(size: 44, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 1200)
            if controller.episodeNumber > 0, !controller.isLiveAction || !episodeTitle.isEmpty {
                Text(episodeTitle.isEmpty ? "Episode \(controller.episodeNumber)" : "Episode \(controller.episodeNumber) · \(episodeTitle)")
                    .font(.system(size: 24))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                    .padding(.bottom, 12)
            }
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
            Text(PlayerController.withElapsed(controller.resolveStatus ?? "Finding a stream", controller.resolveElapsedSeconds))
                .font(.system(size: 22)).monospacedDigit()
                .foregroundStyle(.white.opacity(0.8))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        // Holds focus so Back reaches `onExitCommand`; nothing here is
        // pressable, and the pages under it are disabled.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onExitCommand(perform: onCancel)
        .onAppear { focused = true }
    }
}

// MARK: - Resolving card

/// "Finding a stream", with the seconds counting up and a Cancel the remote
/// can reach. Focus is handed to it on appearance: the card is the only
/// control on screen worth pressing while a resolve runs, and without the
/// hand-off the Menu button was the only way out.
struct TVResolvingCard: View {
    let startedAt: Date
    let status: String?
    let onCancel: () -> Void

    @FocusState private var cancelFocused: Bool

    var body: some View {
        HStack(spacing: 24) {
            ProgressView()
                .tint(SumiTheme.indigo)
            VStack(alignment: .leading, spacing: 4) {
                Text(status ?? "Finding a stream…")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(SumiTheme.foreground)
                    .lineLimit(1)
                    .animation(.smooth, value: status)
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    Text("\(max(0, Int(context.date.timeIntervalSince(startedAt))))s")
                        .font(.system(size: 20)).monospacedDigit()
                        .foregroundStyle(SumiTheme.muted)
                }
            }
            Spacer(minLength: 24)
            Button("Cancel", action: onCancel)
                .focused($cancelFocused)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
        .frame(maxWidth: 900)
        .background(SumiTheme.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(SumiTheme.border, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 30, y: 10)
        .focusSection()
        .onAppear { cancelFocused = true }
    }
}

/// A failed play, with the retry the model offers when one might help and
/// a Dismiss the remote can reach. Same slot and shape as the resolving
/// card it follows.
struct TVErrorCard: View {
    let message: String
    let retry: (() -> Void)?
    let onDismiss: () -> Void

    @FocusState private var dismissFocused: Bool

    var body: some View {
        HStack(spacing: 24) {
            Image(anicat: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundStyle(SumiTheme.warning)
            Text(message)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(SumiTheme.foreground)
                .lineLimit(3)
            Spacer(minLength: 24)
            if let retry {
                Button("Retry") {
                    onDismiss()
                    retry()
                }
            }
            Button("Dismiss", action: onDismiss)
                .focused($dismissFocused)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
        .frame(maxWidth: 1100)
        .background(SumiTheme.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(SumiTheme.border, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 30, y: 10)
        .focusSection()
        .onAppear { dismissFocused = true }
    }
}
#endif
