// AppModel, detail domain: opening and closing a title's page with its
// history and forward stack, loading and caching the detail record, and the
// list mutations the page offers (status, watched, favourite, remove).

import Foundation
import SwiftUI
import Observation
import AnicatCoreKit

extension AppModel {
    static func episodeItems(from d: MediaDetail) -> [MediaDetailView.EpisodeItem] {
        d.episodes.map { e in
            MediaDetailView.EpisodeItem(
                id: Int64(e.number),
                number: Int(e.number),
                title: e.title,
                thumbnailURL: e.thumbnail.flatMap(URL.init(string:)),
                isWatched: e.isWatched,
                progressPercent: e.progressPercent,
                synopsis: e.synopsis,
                airDate: e.airDate,
                airingAt: e.airingAt,
                runtimeMinutes: e.runtimeMinutes.map(Int.init),
                isAired: e.isAired
            )
        }
        .sorted { $0.number < $1.number }
    }

    /// Opens the detail page for a title, fetching real AniList metadata and real streaming/registry episodes.
    public func openDetail(id: Int64, title: String? = nil, coverURL: URL? = nil, isManga: Bool = false) async {
        // If already loading or displaying this exact title, do not re-trigger or cancel the existing in-flight task
        if loadingCatalogId == id || (selectedMediaDetails?.id == id && !isDetailLoading) {
            if let task = activeDetailTask {
                await task.value
            }
            return
        }

        // Only save current title to history if it's a different title and not a provisional loading placeholder
        if let current = selectedMediaDetails, current.id != id, !isDetailLoading {
            detailHistory.append(currentDetailStep(current))
        }
        detailForwardStack = []
        detailSteppedBack = false
        // A fresh forward navigation (a relation click, not a back/forward
        // step) should use the new page's own default tab, not whatever a
        // previous back-step happened to leave here.
        restoredDetailTab = nil
        activeDetailTask?.cancel()
        activeDetailExtrasTask?.cancel()
        loadingCatalogId = id
        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.loadDetail(id: id, title: title, coverURL: coverURL, isManga: isManga)
        }
        activeDetailTask = task
        await task.value
    }

    /// Goes back one level in `detailHistory`, or all the way home when it's
    /// empty. Shared by the swipe-back gesture, the detail page's close
    /// button, and the mouse back button/Alt+Left — matching the web, where
    /// all three call the same `closeDetail`.
    ///
    /// `animated: false` is for a page the back-swipe has already carried off.
    public func closeDetail(animated: Bool = true) {
        activeDetailTask?.cancel()
        activeDetailExtrasTask?.cancel()
        guard let previous = detailHistory.popLast() else {
            // Dropping all the way out to home clears the forward stack —
            // home is the root feed, not a detail page, so forward gestures
            // must never hijack home-screen shelf scrolling or reopen details.
            detailForwardStack = []
            // The poster flies back into the card it came from, so closing
            // reverses the open rather than dissolving over the shelf.
            //
            // `openingDetailSourceKey` is what gives that card its half of
            // the `matchedGeometryEffect` pair (see `HomeShelf`), so clearing
            // it in the same transaction as `selectedMediaDetails` left the
            // leaving poster with nothing to interpolate towards and it
            // simply faded. It is cleared after the animation instead, which
            // is the whole difference between a morph and a cross-fade.
            // Nothing under the pointer should light up because the page
            // above it went away. See `suppressHoverUntilPointerMoves`.
            #if os(macOS)
            HoverActivityMonitor.shared.suppressHoverUntilPointerMoves()
            #endif
            // No morph back: the poster's page has already left the window.
            // The transaction also stops the feed's `.animation(value:)`,
            // under which a Discover card flew in from the page's poster.
            // Not unpaired earlier, mid-slide: the swipe stalled halfway.
            guard animated else {
                var unanimated = Transaction()
                unanimated.disablesAnimations = true
                withTransaction(unanimated) {
                    openingDetailSourceKey = nil
                    selectedMediaDetails = nil
                }
                return
            }
            withAnimation(.sumi(.morphReturn)) {
                selectedMediaDetails = nil
            } completion: { [weak self] in
                self?.openingDetailSourceKey = nil
            }
            return
        }
        // Stepping back to a previous entry in `detailHistory`, not a card
        // tap — no source card to morph from, so this is a plain fade.
        openingDetailSourceKey = nil
        detailSteppedBack = true
        if let current = selectedMediaDetails, !isDetailLoading {
            detailForwardStack.append(currentDetailStep(current))
        }
        restoredDetailTab = previous.tab
        restore(previous)
    }

    /// The step the open page would be, for the stacks.
    func currentDetailStep(_ details: HeroBanner.Details) -> DetailStep {
        DetailStep(
            id: details.id,
            isManga: Self.isMangaFormat(details.format),
            catalog: currentDetailCatalog,
            tab: currentDetailTab
        )
    }

    /// Re-opens one step, through the catalog it belongs to.
    ///
    /// Both directions go through here so a back and a forward cannot
    /// disagree about which path a step reloads on -- and a cinema step must
    /// not reload on AniList's, which is what made Back on a film land on
    /// whatever anime shares its number.
    func restore(_ step: DetailStep) {
        if step.catalog != .anilist {
            let steppedBack = detailSteppedBack
            let task = Task { [weak self] () -> Void in
                guard let self else { return }
                await self.openCinemaDetail(
                    catalog: step.catalog,
                    id: step.id,
                    title: self.cinemaKnownTitles[CinemaTitleKey(catalog: step.catalog, id: step.id)],
                    steppedBack: steppedBack,
                    isRestore: true
                )
            }
            activeDetailTask = task
            return
        }
        // Load cached snapshot immediately so the transition renders
        // synchronously without waiting for an async Task to start up.
        if let cached = DetailCache.load(id: step.id, isManga: step.isManga) {
            withAnimation(.easeInOut(duration: 0.32)) {
                selectedEpisodes = cached.episodes
                selectedMangaChapters = Self.isJapaneseManga ? [] : cached.mangaChapters
                selectedRelations = cached.relations
                selectedRecommendations = cached.recommendations
                selectedCharacters = cached.characters
                selectedDiscussions = cached.discussions
                selectedMediaDetails = cached.details
            }
        }
        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.loadDetail(id: step.id, isManga: step.isManga)
        }
        activeDetailTask = task
    }

    public func goForwardDetail() {
        activeDetailTask?.cancel()
        activeDetailExtrasTask?.cancel()
        guard let next = detailForwardStack.popLast() else { return }
        openingDetailSourceKey = nil
        detailSteppedBack = false
        if let current = selectedMediaDetails, !isDetailLoading {
            detailHistory.append(currentDetailStep(current))
        }
        restoredDetailTab = next.tab
        restore(next)
    }

    public nonisolated static func isMangaFormat(_ format: String?) -> Bool {
        format == "MANGA" || format == "NOVEL" || format == "ONE_SHOT"
    }

    /// Closes the detail page and drops the whole `detailHistory`, unlike
    /// `closeDetail()` which pops one level. Use this when leaving the detail
    /// page for somewhere else entirely (switching sidebar sections), where
    /// there's nothing to go "back" to.
    public func clearDetail() {
        activeDetailTask?.cancel()
        activeDetailExtrasTask?.cancel()
        #if os(macOS)
        HoverActivityMonitor.shared.suppressHoverUntilPointerMoves()
        #endif
        // Same reason as `closeDetail`: the source card has to keep its half
        // of the morph pair until the transition finishes.
        withAnimation(.sumi(.morphReturn)) {
            selectedMediaDetails = nil
        } completion: { [weak self] in
            self?.openingDetailSourceKey = nil
        }
        detailHistory = []
        detailForwardStack = []
    }

    func loadDetail(id: Int64, title: String? = nil, coverURL: URL? = nil, isManga: Bool, forceRefresh: Bool = false) async {
        guard let engine, !Task.isCancelled else { return }
        loadingCatalogId = id
        detailGeneration += 1
        // Episode numbers repeat across titles, so a stale entry here would
        // show as "downloaded"/"downloading" on the wrong show's episode 1
        // the moment the detail page switches.
        downloadStates = [:]
        // cinemaExtras is TMDB-only state; left set from a previous Cinema
        // page it survived the switch to an AniList page and rendered a
        // "Details" tab with the old title's season count on every anime
        // opened afterward. Bumping detailGeneration above is what stops a
        // still-in-flight Cinema extras task from writing it right back:
        // its own guard checks the generation it captured at its own start,
        // not `selectedMediaDetails`, which this function can legitimately
        // leave untouched (the `alreadyShowing` fast path below) while its
        // own fetch is still in flight.
        cinemaExtras = nil
        isCinemaExtrasLoading = false

        // Read before `.load()` touches the file's mtime for its own LRU
        // purposes, or every read would measure as "just saved".
        let cacheAge = DetailCache.ageInSeconds(id: id, isManga: isManga)

        // A cached snapshot renders immediately and the real fetch below
        // still runs and replaces it — this only skips the blank spinner,
        // never the refresh. Without it, every open (even a title seen many
        // times) paid AniList's full round trip up front, and a session
        // that had already made a few other AniList calls could be sitting
        // behind that client's own proactive rate-limit backoff on top of
        // it (see `anilist/client.rs`) — invisible as a "why is this only
        // sometimes slow" spinner instead of the load it actually was.
        let cached = DetailCache.load(id: id, isManga: isManga)
        // Only paint a snapshot over a page that is not already on screen.
        // A refresh of the open page -- what every mark-watched click ends
        // in -- would otherwise replace the optimistic flip the viewer just
        // made with the snapshot written before it, animate that, and
        // animate back a moment later when the fetch lands. The checkbox
        // ticked twice on its way to the state it already had.
        let alreadyShowing = selectedMediaDetails?.id == id
        if let cached, !alreadyShowing {
            // Still loading under the Japanese setting: the snapshot's chapters
            // are withheld, and an empty list with no skeleton read as "No
            // Japanese chapters" for the length of the fetch.
            isDetailLoading = isManga && Self.isJapaneseManga
            // Explicit for the same reason as `closeDetail()`: an
            // `.animation(value:)` modifier watching this `@Observable`
            // property doesn't reliably animate its insertion transition.
            // The morph spring, because this transaction carries the poster
            // hand-off; the container no longer supplies one.
            withAnimation(.sumi(.morph)) {
                selectedEpisodes = cached.episodes
                selectedMangaChapters = Self.isJapaneseManga ? [] : cached.mangaChapters
                selectedRelations = cached.relations
                selectedRecommendations = cached.recommendations
                selectedCharacters = cached.characters
                selectedDiscussions = cached.discussions
                selectedMediaDetails = cached.details
            }
            // The fresh-snapshot path below returns before the fetch that
            // otherwise reads which chapters are on disk: reopening a title
            // within the freshness window showed none of its three
            // downloaded chapters as "Downloaded".
            chapterOfflineStates = [:]
            loadOfflineChapters()
        } else if !alreadyShowing {
            // Optimistic immediate transition: render provisional details and skeletons in 0ms!
            let provisionalTitle = title ?? knownTitles[id] ?? "Loading..."
            let provisional = HeroBanner.Details(
                id: id,
                title: provisionalTitle,
                coverURL: coverURL,
                format: isManga ? "MANGA" : "ANIME"
            )
            isDetailLoading = true
            withAnimation(.sumi(.morph)) {
                selectedEpisodes = []
                selectedMangaChapters = []
                selectedRelations = []
                selectedRecommendations = []
                selectedCharacters = []
                selectedDiscussions = []
                selectedMediaDetails = provisional
            }
        }

        // Cache is recent enough to trust outright — skip the network round
        // trip entirely rather than "render cache, then sync anyway".
        // A manga snapshot's chapters are trusted only in English: under the
        // Japanese setting they are never painted, and one saved while it was
        // on holds none. Taking this path then left the list empty until the
        // switch was flipped again, which forced a refresh.
        let chaptersTrusted = !isManga || (!Self.isJapaneseManga && cached?.mangaChapters.isEmpty == false)
        if !forceRefresh, cached != nil, chaptersTrusted, let cacheAge, cacheAge < Self.detailFreshnessWindow {
            loadingCatalogId = nil
            isDetailLoading = false
            // The volumes are not part of the snapshot, so this path has to
            // ask for them even though it is skipping the network otherwise.
            if let shown = selectedMediaDetails, shown.id == id {
                await refreshNovelVolumes(for: shown)
            }
            return
        }

        defer {
            isLoading = false
            if loadingCatalogId == id {
                loadingCatalogId = nil
            }
            if self.selectedMediaDetails?.id == id && self.isDetailLoading {
                self.isDetailLoading = false
            }
        }
        do {
            if Task.isCancelled { return }
            let d: MediaDetail
            do {
                d = try await engine.mediaDetail(catalogId: id, isManga: isManga)
            } catch AnicatError.Network(let msg) where msg.contains("429") {
                // Rate limited, not the wrong type: asking again as the other
                // type slept out the same AniList cooldown a second time,
                // up to a minute more of a page with no episodes.
                throw AnicatError.Network(msg: msg)
            } catch {
                if Task.isCancelled { return }
                d = try await engine.mediaDetail(catalogId: id, isManga: !isManga)
            }
            if Task.isCancelled { return }
            let episodes = Self.episodeItems(from: d)
            var chapters: [MediaDetailView.MangaChapterItem] = []
            // `mangaChapters` only ever searches MangaDex, which carries
            // manga/manhwa/manhua — never prose light novels. Sending a
            // NOVEL-format title through it wasn't just returning nothing:
            // MangaDex's own title search would occasionally match an
            // unrelated manga with a similar name and hand back ITS
            // chapters, which the reader then opened as if they were the
            // novel's own pages. There is no light-novel content source
            // wired up in the native app yet — see `MediaDetailView`'s
            // `.manga` tab case, which shows a distinct "not available"
            // empty state for `format == "NOVEL"` rather than the generic
            // "no chapters found" a real manga search failure gets.
            //
            // A novel now has a source of its own (`reader::lnori`), but it
            // still must not go down the line above: the hazard that comment
            // describes is MangaDex's, not an absence of anywhere to send it.
            if d.format == "NOVEL" {
                if Task.isCancelled { return }
                if novelVolumesTitle != d.title {
                    novelVolumesTitle = d.title
                    await loadLightNovelVolumes(title: d.title, romajiTitle: d.romajiTitle)
                }
            } else if isManga || d.chapterCount != nil || Self.isMangaFormat(d.format) {
                if Task.isCancelled { return }
                // Volumes from a novel opened earlier would otherwise still
                // be sitting under a manga's chapter list.
                novelVolumes = []
                novelSourceMissing = false
                let fetched = (try? await engine.mangaChapters(detail: d)) ?? []
                chapters = fetched.map {
                    MediaDetailView.MangaChapterItem(id: $0.id, number: $0.number, title: $0.title, scanlationGroup: $0.scanlationGroup)
                }
            } else {
                novelVolumes = []
                novelSourceMissing = false
            }
            if Task.isCancelled { return }

            let relations = d.relations.map { r in
                MediaDetailView.RelationItem(
                    id: r.catalogId,
                    relationType: r.relationType,
                    title: r.title,
                    format: r.format,
                    coverURL: URL(string: r.coverImage),
                    status: r.status,
                    averageScore: r.averageScore.map(Int.init)
                )
            }

            let recommendations = d.recommendations.map { rec in
                MediaDetailView.RecommendationItem(
                    id: rec.catalogId,
                    title: rec.title,
                    format: rec.format,
                    coverURL: URL(string: rec.coverImage),
                    averageScore: rec.averageScore.map(Int.init),
                    rating: rec.rating.map(Int.init)
                )
            }

            // The page can have moved on during the fetch. Cancellation
            // covers `openDetail`'s own task; this covers a refresh that
            // was started for the page and finished after it closed.
            guard selectedMediaDetails?.id == id || loadingCatalogId == id else { return }
            self.selectedEpisodes = episodes
            if currentPlaybackCatalogId == id {
                playbackEpisodes = episodes
                playbackEpisodesCatalogId = id
                updateEpisodeNavigationState()
            }
            self.selectedMangaChapters = chapters
            // Which of them are already on disk, so a downloaded chapter
            // shows as downloaded rather than offering to fetch it again.
            self.chapterOfflineStates = [:]
            self.loadOfflineChapters()
            self.selectedRelations = relations
            self.selectedRecommendations = recommendations
            // Characters/discussions are fetched separately below and
            // weren't part of this response — falling back to whatever the
            // cache already had (rather than always clearing to empty) is
            // what stops the cast grid this function just rendered from
            // cache flashing empty the instant this fresh fetch lands.
            self.selectedCharacters = cached?.characters ?? []
            self.selectedDiscussions = cached?.discussions ?? []
            let fixture = ScreenshotFixtures.isEnabled
                ? ScreenshotFixtures.listEntry(episodeCount: (d.episodeCount ?? d.chapterCount).map(Int.init)) : nil
            let freshDetails = HeroBanner.Details(
                id: d.catalogId,
                title: d.title,
                romajiTitle: d.romajiTitle,
                bannerURL: d.bannerImage.flatMap(URL.init(string:)),
                coverURL: URL(string: d.coverImage),
                format: d.format,
                year: d.year.map(Int.init),
                studio: d.studio,
                synopsis: d.synopsis,
                genres: d.genres,
                averageScore: d.averageScore.map(Int.init),
                nextEpisodeText: nil,
                status: d.status,
                episodeCount: (d.episodeCount ?? d.chapterCount).map(Int.init),
                resumeEpisode: fixture?.resumeEpisode ?? d.resumeEpisode.map(Int.init),
                resumeSeconds: fixture.map { $0.resumeSeconds } ?? d.resumeSeconds.map(Int.init),
                prequel: d.prequel.map(Self.relation),
                sequel: d.sequel.map(Self.relation),
                listStatus: fixture?.status ?? d.listStatus,
                userScore: fixture == nil ? d.userScore : nil,
                listEntryId: d.listEntryId,
                listProgress: fixture?.progress ?? d.listProgress.map(Int.init),
                isFavourite: d.isFavourite,
                malId: d.malId,
                trailerSite: d.trailerSite,
                trailerId: d.trailerId,
                trailerThumbnail: d.trailerThumbnail,
                studios: d.studios.map {
                    HeroBanner.Details.StudioRef(id: $0.id, name: $0.name, isMain: $0.isMain)
                }
            )
            if cached == nil {
                withAnimation(.easeInOut(duration: 0.24)) {
                    self.selectedMediaDetails = freshDetails
                    self.isDetailLoading = false
                }
            } else {
                self.selectedMediaDetails = freshDetails
                self.isDetailLoading = false
            }
            recordAniListSuccess()
            persistDetailCache(id: id, isManga: isManga)

            // Asynchronously load real Cast & Staff and Discussions from AniList if not already populated
            activeDetailExtrasTask?.cancel()
            // Always asked: the engine's own cache answers a repeat visit
            // without a request, and skipping it whenever the snapshot had a
            // cast left every snapshot from before cast pagination at 25.
            let needsCharacters = true
            let needsDiscussions = (cached?.discussions.isEmpty ?? true) || self.selectedDiscussions.isEmpty
            if needsCharacters || needsDiscussions {
                activeDetailExtrasTask = Task { [weak self, weak engine] in
                    guard let self, let engine, !Task.isCancelled else { return }
                    if needsCharacters {
                        defer { if !Task.isCancelled { self.castSettledId = id } }
                        if let chars = try? await engine.mediaCharacters(catalogId: id) {
                            guard !Task.isCancelled else { return }
                            let mapped = chars.map { c in
                                MediaDetailView.CharacterItem(
                                    id: c.id,
                                    name: c.name,
                                    imageURL: c.imageUrl.flatMap(URL.init(string:)),
                                    role: c.role,
                                    voiceActorName: c.voiceActorName,
                                    voiceActorImageURL: c.voiceActorImageUrl.flatMap(URL.init(string:))
                                )
                            }
                            if self.selectedMediaDetails?.id == id {
                                self.selectedCharacters = mapped
                                self.persistDetailCache(id: id, isManga: isManga)
                            }
                        }
                    }
                    if needsDiscussions {
                        guard !Task.isCancelled else { return }
                        if let disc = try? await engine.mediaDiscussions(catalogId: id) {
                            guard !Task.isCancelled else { return }
                            let mapped = disc.map { t in
                                MediaDetailView.DiscussionItem(
                                    id: t.id,
                                    title: t.title,
                                    replyCount: Int(t.replyCount),
                                    viewCount: Int(t.viewCount),
                                    authorName: t.authorName,
                                    authorAvatarURL: t.authorAvatarUrl.flatMap(URL.init(string:)),
                                    repliedAt: t.repliedAt
                                )
                            }
                            if self.selectedMediaDetails?.id == id {
                                self.selectedDiscussions = mapped
                                self.persistDetailCache(id: id, isManga: isManga)
                            }
                        }
                    }
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            // AppLog, not print: block-buffered print left the phone's log
            // with no trace of an empty detail page the owner reported.
            AppLog.write("[detail] \(id) failed (snapshot \(cached == nil ? "none" : "shown")): \(error.localizedDescription)")
            self.isDetailLoading = false
            recordAniListFailure(error)
            // A cached snapshot is already on screen (from the top of this
            // function) — a failed refresh shouldn't blank it out from under
            // the viewer, just quietly leave what's already showing.
            if cached == nil {
                let msg = error.localizedDescription
                errorMessage = "Could not open that title: \(msg)"
                // Roll back provisional screen so viewer isn't left on an empty zombie page
                if self.selectedMediaDetails?.id == id {
                    if let previous = self.detailHistory.popLast() {
                        self.detailSteppedBack = true
                        self.restoredDetailTab = previous.tab
                        // Through its own catalog, like every other restore.
                        self.restore(previous)
                    } else {
                        withAnimation(.easeInOut(duration: 0.32)) {
                            self.selectedMediaDetails = nil
                        }
                    }
                }
            }
        }
    }

    /// Snapshots the detail page's current in-memory state to disk under
    /// `(id, isManga)`. Called after each piece of the page lands (initial
    /// detail, then characters, then discussions) so a cache read later gets
    /// whatever was available last time, not just what happened to be ready
    /// at the very first save.
    func persistDetailCache(id: Int64, isManga: Bool) {
        guard let details = selectedMediaDetails, details.id == id else { return }
        DetailCache.save(
            DetailCache.Snapshot(
                details: details,
                episodes: selectedEpisodes,
                mangaChapters: Self.isJapaneseManga ? [] : selectedMangaChapters,
                relations: selectedRelations,
                recommendations: selectedRecommendations,
                characters: selectedCharacters,
                discussions: selectedDiscussions
            ),
            id: id,
            isManga: isManga
        )
    }

    public func openDetail(catalogId: Int64, title: String? = nil, coverURL: URL? = nil, isManga: Bool = false) async {
        await openDetail(id: catalogId, title: title, coverURL: coverURL, isManga: isManga)
    }

    /// Speculatively warms up in-memory/disk caches for a title when hovered on desktop.
    public func prefetchDetail(id: Int64, isManga: Bool) {
        guard let engine, !isAniListDown else { return }
        guard !activePrefetches.contains(id) else { return }
        // An existence check, not `DetailCache.load`: this runs on the main
        // actor for every card the pointer crosses, and `load` reads the
        // whole snapshot, rewrites its mtime and decodes every episode and
        // character just to be compared against nil.
        if FileManager.default.fileExists(atPath: DetailCache.fileURL(id: id, isManga: isManga).path) { return }
        activePrefetches.insert(id)
        Task(priority: .background) { [weak self, weak engine] in
            guard let self, let engine else { return }
            defer { self.activePrefetches.remove(id) }
            // 200ms debounce to avoid triggering on quick cursor sweeps across cards
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            _ = try? await engine.mediaDetail(catalogId: id, isManga: isManga)
        }
    }

    /// Same format check `RootView`/`MediaDetailView` already use to route
    /// play vs. read actions for the open title.
    func currentDetailIsManga() -> Bool {
        guard let format = selectedMediaDetails?.format else { return false }
        return format == "MANGA" || format == "NOVEL" || format == "ONE_SHOT"
    }

    /// Changes the signed-in user's AniList list entry for the open title —
    /// status, score, or progress, independently. Refetches the detail page
    /// afterward rather than updating local state optimistically, so what's
    /// shown is what AniList actually saved.
    public func updateListEntry(status: String? = nil, score: Double? = nil, progress: Int64? = nil) async {
        guard let engine, let details = selectedMediaDetails else { return }
        // Shown now, saved after. The save goes through the AniList client's
        // rate limiter, which after a 429 holds every request for up to a
        // minute: the owner picked a status, the menu stayed on "Add to
        // List" for that minute, and it read as broken ("i cant add things
        // to my list"; log: 429 at 21:04:17, then saves waiting 55 s and
        // 10 s). A failure below puts the old status back.
        let previousStatus = details.listStatus
        if let status { selectedMediaDetails?.listStatus = status }
        // Rewatching picked from the menu on a finished title starts the
        // round at 0. Left at the total, the Up Next row's next episode is
        // total + 1: "Ep 13 / 12" on Spy x Family.
        var progress = progress
        if status == "REPEATING", previousStatus != "REPEATING", progress == nil,
           let total = details.episodeCount, total > 0, (details.listProgress ?? 0) >= total {
            progress = 0
        }
        // Before the save, not after it: the buffering does not depend on
        // AniList accepting the write, and a held save should not hold it.
        // Only on the move into Watching: re-picking the status a title
        // already has would search again for nothing. A mark-watched that
        // flips a planned title to Watching passes its own progress, which
        // is the newer of the two.
        if status == "CURRENT", previousStatus != "CURRENT", previousStatus != "REPEATING",
           !currentDetailIsManga() {
            preresolveStartedTitle(
                id: details.id,
                title: details.title,
                progress: Int(progress ?? Int64(details.listProgress ?? 0)),
                total: Int(details.episodeCount ?? 0)
            )
        }
        let began = Date()
        do {
            try await engine.updateListEntry(catalogId: details.id, status: status, score: score, progress: progress)
            AppLog.write("[list] \(details.id) status=\(status ?? "-") score=\(score.map { "\($0)" } ?? "-") progress=\(progress.map { "\($0)" } ?? "-") saved in \(String(format: "%.1f", Date().timeIntervalSince(began)))s")
            recordAniListSuccess()
            // Off the Up Next shelf at once when the title leaves the
            // watching list; the background re-read below confirms it.
            if let status, status != "CURRENT", status != "REPEATING" {
                upNextItems.removeAll { $0.id == details.id }
                watchingSummaries.removeAll { $0.catalogId == details.id }
                watchingItems.removeAll { $0.id == details.id }
            }
            refreshListsAfterEdit()
            // Not `openDetail(id:)`: its "already viewing this title" guard
            // (`selectedMediaDetails?.id == id && !isDetailLoading`) always
            // matches here, since this mutation runs on the page currently
            // open — so it silently no-op'd instead of refreshing, and the
            // mark-watched checkbox (this is also what it calls) looked like
            // it did nothing after a real, slow AniList round trip.
            // `loadDetail` is the same fetch without that dedup guard.
            // `forceRefresh` because this mutation just made the cache stale
            // by definition — the freshness-window skip below exists for
            // "reopened the same title I already just saw", not this.
            await loadDetail(id: details.id, isManga: currentDetailIsManga(), forceRefresh: true)
        } catch {
            AppLog.write("[list] \(details.id) save failed after \(String(format: "%.1f", Date().timeIntervalSince(began)))s: \(error.localizedDescription)")
            if status != nil, selectedMediaDetails?.id == details.id {
                selectedMediaDetails?.listStatus = previousStatus
            }
            recordAniListFailure(error)
            errorMessage = "Could not update AniList: \(error.localizedDescription)"
        }
    }

    public func toggleFavourite() async {
        guard let engine, let details = selectedMediaDetails else { return }
        let isManga = currentDetailIsManga()
        do {
            let now = try await engine.toggleFavourite(
                catalogId: details.id, isManga: isManga, currentlyFavourite: details.isFavourite)
            recordAniListSuccess()
            PlayerLog.write("[favourite] \(details.id): was \(details.isFavourite), now \(now)")
            // Taken from the mutation's answer, not from a refetch: seven
            // presses in a row logged "was true, now true" because the
            // detail query re-read after each toggle returned the value from
            // before it. The engine patches its own cached row to the same
            // answer, so the snapshot here is what a reopen will read too.
            guard selectedMediaDetails?.id == details.id else { return }
            selectedMediaDetails?.isFavourite = now
            if var snapshot = DetailCache.load(id: details.id, isManga: isManga) {
                snapshot.details.isFavourite = now
                DetailCache.save(snapshot, id: details.id, isManga: isManga)
            }
        } catch {
            recordAniListFailure(error)
            errorMessage = "Could not update favourite: \(error.localizedDescription)"
        }
    }

    /// Removes a shelf card's title from the list by its entry id, with no
    /// detail page involved. For the entry whose media AniList no longer
    /// serves: `loadDetail` answers "AniList: Not Found" for it, so the page
    /// and its own Remove never open, and the row was stuck on the shelf.
    public func removeListEntry(of item: MediaCard.Item) async {
        guard let engine, let entryId = item.listEntryId else { return }
        do {
            try await engine.removeFromList(listEntryId: entryId)
            recordAniListSuccess()
            mangaReading.removeAll { $0.id == item.id }
            novelReading.removeAll { $0.id == item.id }
            mangaPlanning.removeAll { $0.id == item.id }
            novelPlanning.removeAll { $0.id == item.id }
            refreshListsAfterEdit()
        } catch {
            recordAniListFailure(error)
            errorMessage = "Could not remove from AniList: \(error.localizedDescription)"
        }
    }

    /// Removes the open title from the signed-in user's list entirely.
    public func removeFromList() async {
        guard let engine, let details = selectedMediaDetails, let entryId = details.listEntryId else { return }
        do {
            try await engine.removeFromList(listEntryId: entryId)
            recordAniListSuccess()
            upNextItems.removeAll { $0.id == details.id }
            watchingSummaries.removeAll { $0.catalogId == details.id }
            watchingItems.removeAll { $0.id == details.id }
            refreshListsAfterEdit()
            // Not `openDetail(id:)` — see the identical fix on
            // `updateListEntry`: its "already viewing this title" guard
            // always matches here since this runs on the page currently
            // open, so the refresh silently no-op'd and the list-status
            // menu kept showing the removed entry's old status.
            await loadDetail(id: details.id, isManga: currentDetailIsManga(), forceRefresh: true)
        } catch {
            recordAniListFailure(error)
            errorMessage = "Could not remove from AniList: \(error.localizedDescription)"
        }
    }

    /// The player's 85% auto-advance, which cannot go through
    /// `setEpisodeWatched`/`updateListEntry` unconditionally: both open with
    /// `guard let details = selectedMediaDetails`, and playback started from
    /// a home shelf has no detail page open at all — so bingeing from the
    /// home screen advanced the local watch registry on every episode while
    /// AniList silently never moved. With the page open this still routes
    /// through the checkbox's own path so the list updates optimistically
    /// under the viewer; without it, the entry's current state is fetched
    /// (one call, once per episode, only on the threshold crossing) and the
    /// mutation is sent directly.
    /// `contiguousOnly` refuses the write when the episode is more than one
    /// past what AniList already has. The next-episode button uses it:
    /// AniList's progress is cumulative, so sending 20 from a list sitting
    /// at 5 marks 6 to 19 watched as well. Tapping Next to skip ahead should
    /// mark the episode being left, not the fifteen it jumped over.
    func advanceAniListProgress(
        catalogId: Int64,
        episode: Int,
        contiguousOnly: Bool = false
    ) async {
        if let details = selectedMediaDetails, details.id == catalogId {
            let progress = Int(details.listProgress ?? 0)
            let rewatch = Self.beginsRewatch(episode: episode, episodeCount: details.episodeCount,
                                             listStatus: details.listStatus, listProgress: progress)
            guard progress < episode || rewatch else { return }
            guard !contiguousOnly || rewatch || episode <= progress + 1 else { return }
            await setEpisodeWatched(episode, watched: true)
            return
        }
        guard let engine else { return }
        do {
            let detail = try await engine.mediaDetail(catalogId: catalogId, isManga: false)
            // Read from AniList rather than assumed 0: without the detail
            // page there is no local copy of the entry, and re-sending a
            // progress the list already passed would drag it backwards on a
            // rewatch.
            let listed = Int(detail.listProgress ?? 0)
            let total = (detail.episodeCount ?? detail.chapterCount).map(Int.init)
            let rewatch = Self.beginsRewatch(episode: episode, episodeCount: total,
                                             listStatus: detail.listStatus, listProgress: listed)
            guard listed < episode || rewatch else { return }
            guard !contiguousOnly || rewatch || episode <= listed + 1 else { return }
            let (progress, status) = Self.listEntryUpdate(
                episode: episode,
                watched: true,
                episodeCount: total,
                listStatus: detail.listStatus,
                listProgress: listed
            )
            try await engine.updateListEntry(
                catalogId: catalogId,
                status: status,
                score: nil,
                progress: Int64(progress)
            )
            recordAniListSuccess()
            refreshListsAfterEdit()
        } catch {
            recordAniListFailure(error)
        }
    }

    /// Every row up to `progress` watched and the rest not, ahead of the
    /// AniList mutation that will confirm it. `isAired` is carried across:
    /// the rebuild used to leave it out, and the initializer's default read
    /// an unaired row as aired, and playable, until the re-fetch landed.
    func markEpisodesWatchedOptimistically(upTo progress: Int) {
        selectedEpisodes = selectedEpisodes.map { ep in
            let shouldBeWatched = ep.number <= progress
            guard ep.isWatched != shouldBeWatched else { return ep }
            return MediaDetailView.EpisodeItem(
                id: ep.id,
                number: ep.number,
                title: ep.title,
                thumbnailURL: ep.thumbnailURL,
                isWatched: shouldBeWatched,
                progressPercent: ep.progressPercent,
                synopsis: ep.synopsis,
                airDate: ep.airDate,
                airingAt: ep.airingAt,
                runtimeMinutes: ep.runtimeMinutes,
                isAired: ep.isAired
            )
        }
    }

    /// The episode list's mark-watched checkbox. Mirrors
    /// `handleUpdateProgress` in MediaDetail.tsx: watching episode N sets
    /// progress to N; un-watching it sets progress to N-1. Unlike the web
    /// build (which re-fetches the whole title server-side just to learn the
    /// episode total), the clamp-to-total-and-complete safety net runs here
    /// against `episodeCount`, already in hand from the open detail page —
    /// covers a provider that lists one extra episode (e.g. a special
    /// counted as `total+1`) without a second round trip.
    public func setEpisodeWatched(_ episode: Int, watched: Bool) async {
        guard let details = selectedMediaDetails else { return }
        let (progress, status) = Self.listEntryUpdate(
            episode: episode,
            watched: watched,
            episodeCount: details.episodeCount,
            listStatus: details.listStatus,
            listProgress: details.listProgress
        )
        // Optimistic: `updateListEntry` below is a real AniList mutation
        // followed by a full re-fetch to reconcile — two sequential network
        // round trips before the checkbox would otherwise show anything.
        // Flipping locally first (same progress-cutoff rule the server uses)
        // makes the toggle feel instant; the re-fetch still lands afterward
        // and corrects this if the server's answer differs.
        markEpisodesWatchedOptimistically(upTo: progress)
        // An un-check has to forget the local watch record too, not just move
        // AniList's progress down. `episode_is_watched` is
        // `local_percent >= 85.0 || number <= anilist_progress`, so a history
        // row past 85% pinned the box on whatever the list said: un-checking
        // episode 10 of a title watched to 92.9% wrote `progress: 9`, AniList
        // took it, and the row snapped straight back to checked. Six clicks
        // in four seconds, all of them landing, none of them visible.
        //
        // Before the mutation, and awaited: `updateListEntry` ends in a
        // detail reload that rebuilds this list from the local history and
        // the list entry together, so a clear that lands after it is a clear
        // the viewer does not see.
        if !watched, let engine {
            let catalog = playbackCatalogForOpenDetail
            await withCheckedContinuation { continuation in
                engineIOQueue.async {
                    try? engine.clearProgressFrom(
                        catalog: catalog,
                        catalogId: details.id,
                        episodeNumber: Int64(episode)
                    )
                    continuation.resume()
                }
            }
        }

        // A film or a series has no AniList entry, and its id is TMDB's.
        // Sending it to `updateListEntry` anyway asked AniList about a title
        // number that means something else there, or nothing at all --
        // `{"message":"Not Found."}, "Media": null` -- and the viewer got
        // "Could not update AniList" for ticking a box on a series AniList
        // has never heard of. The registry is the only place a cinema watch
        // was ever recorded, so clearing or setting it there is the whole
        // operation.
        guard playbackCatalogForOpenDetail == .anilist else {
            if watched, let engine {
                let catalog = playbackCatalogForOpenDetail
                await withCheckedContinuation { continuation in
                    engineIOQueue.async {
                        try? engine.markEpisodeCompleted(
                            catalog: catalog,
                            catalogId: details.id,
                            episodeNumber: Int64(episode)
                        )
                        continuation.resume()
                    }
                }
            }
            await refreshCinemaDetailAfterPlayback(id: details.id)
            loadWatchStats()
            await loadCinemaLibrary()
            return
        }
        await updateListEntry(status: status, progress: Int64(progress))
    }

    /// Backs the "More from <studio>" shelf. Returns what is already known
    /// straight away and fetches only on a miss, because the shelf asks
    /// from `onAppear` — which fires again every time it scrolls back into
    /// view, and on a studio the viewer has already opened a page for the
    /// answer is sitting in `studioWorks` from that load.
    ///
    /// The current title is not filtered out here: the cache is keyed by
    /// studio and shared by every title that studio made, so the exclusion
    /// belongs to whoever is drawing the shelf.
    public func studioWorks(studioId: Int64) async -> [MediaSummary] {
        if let cached = studioWorks[studioId] { return cached }
        guard let engine, !studioWorksInFlight.contains(studioId) else { return [] }
        studioWorksInFlight.insert(studioId)
        defer { studioWorksInFlight.remove(studioId) }
        guard let detail = try? await engine.studioDetail(studioId: studioId) else { return [] }
        studioWorks[studioId] = detail.media
        return detail.media
    }

    /// The environment value the detail page's studio buttons and shelf
    /// read, bound to this model. Built here rather than at the scene so
    /// both platforms' scenes install the same one.
    public var studioPageActions: StudioPageActions {
        StudioPageActions(
            open: { [weak self] id in self?.openStudio(id: id) },
            works: { [weak self] id in await self?.studioWorkItems(studioId: id) ?? [] }
        )
    }

    /// `studioWorks` in the shape the detail page's shelf draws.
    public func studioWorkItems(studioId: Int64) async -> [MediaDetailView.StudioWorkItem] {
        await studioWorks(studioId: studioId).map {
            MediaDetailView.StudioWorkItem(
                id: $0.catalogId,
                title: $0.title,
                coverImage: $0.coverImage,
                format: $0.format
            )
        }
    }

    static func relation(_ r: RelatedTitle) -> HeroBanner.Details.Relation {
        HeroBanner.Details.Relation(
            id: r.catalogId,
            title: r.title,
            format: r.format,
            coverURL: URL(string: r.coverImage)
        )
    }

    /// The progress/status pair a mark-watched implies. Shared by the
    /// episode list's checkbox and the player's 85% auto-advance rather than
    /// written twice: the two disagreeing is how a binge that finished a
    /// season left the list entry on CURRENT at `total`.
    static func listEntryUpdate(
        episode: Int,
        watched: Bool,
        episodeCount: Int?,
        listStatus: String?,
        listProgress: Int? = nil
    ) -> (progress: Int, status: String?) {
        var progress = watched ? episode : episode - 1
        var status: String?
        if let total = episodeCount, total > 0, progress >= total {
            progress = total
            status = "COMPLETED"
        } else if watched, beginsRewatch(episode: episode, episodeCount: episodeCount,
                                         listStatus: listStatus, listProgress: listProgress) {
            status = "REPEATING"
        } else if watched, progress > 0, listStatus == "PAUSED" || listStatus == "DROPPED" {
            // Watching a shelved title picks it back up. Left Paused or
            // Dropped, it never reached Up Next or Watching, which load only
            // CURRENT and REPEATING, however many episodes were watched.
            status = "CURRENT"
        } else if progress > 0, listStatus == nil || listStatus == "PLANNING" {
            status = "CURRENT"
        }
        return (progress, status)
    }

    /// Watching an episode of a title whose list entry is a finished round
    /// starts the next round. Without it a rewatch wrote nothing at all:
    /// every progress write is skipped while the list is already ahead of
    /// the episode, and a Completed entry sits at the total, so Spy x Family
    /// stayed Completed at 12/12 through episodes 1-3 of a rewatch and never
    /// reached Up Next on the Mac or the TV. Any episode short of the finale,
    /// not only episode 1: the round can begin on another device, or the
    /// first episode can be skipped. Replaying the finale alone is not a new
    /// round. A Rewatching entry still at the total (picked by hand from the
    /// status menu) counts as finished too, or its rewatch was skipped the
    /// same way.
    static func beginsRewatch(episode: Int, episodeCount: Int?, listStatus: String?, listProgress: Int?) -> Bool {
        guard let total = episodeCount, total > 0, episode < total,
              listStatus == "COMPLETED" || listStatus == "REPEATING",
              let listed = listProgress, listed >= total
        else { return false }
        return true
    }
}

/// How far the trackpad back-swipe has pulled the detail page aside. Its own
/// object so that only the two small modifiers reading `offset` re-render on
/// each tick: through `AppModel` every tick re-evaluated `RootView`.
@MainActor @Observable
final class DetailSwipe {
    var offset: CGFloat = 0
    var width: CGFloat = 1
    /// From the release that finishes the close until the page is gone.
    var isFinishing = false
    /// The page a finished swipe closed, hidden until it has unmounted.
    var dismissedPage: Int64?

    var progress: CGFloat { min(max(offset / max(width, 1), 0), 1) }
}
