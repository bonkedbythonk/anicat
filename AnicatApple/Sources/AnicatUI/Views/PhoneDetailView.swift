#if os(iOS)
import SwiftUI

/// The pushed detail page on iPhone.
///
/// Not `MediaDetailView`: that one is an overlay the desktop swaps in over
/// the whole window, with its own back/forward history, a six-tab strip and
/// a two-column body. On a phone the back gesture belongs to the
/// `NavigationStack`, and the strip is four segments: the list (episodes,
/// chapters or volumes), About, Cast, and More (related, recommendations,
/// discussions). Cast and More were shelves inside About until 2026-09-14,
/// which put the cast forty rows under the synopsis and left nowhere for
/// the threads at all.
struct PhoneDetailView: View {
    @Bindable var model: AppModel

    enum Section: String, CaseIterable, Identifiable {
        case episodes = "Episodes"
        case cast = "Cast"
        case more = "More"
        var id: String { rawValue }
    }

    @State private var showTrailer = false
    @State private var showListSheet = false
    @State private var showGallery = false
    /// The episode whose releases the source sheet lists.
    @State private var sourceEpisode: Int?
    /// Nil while the indexers are being searched.
    @State private var sourceReleases: [MediaDetailView.ReleaseCandidateItem]?

    /// A manga's first segment lists chapters, a light novel's lists
    /// volumes. Same slot, same enum: the label is the only thing that
    /// changes, and `Section` drives the picker's tags, which must not.
    private var isManga: Bool {
        guard let details = model.selectedMediaDetails else { return false }
        return AppModel.isMangaFormat(details.format) || !model.selectedMangaChapters.isEmpty
    }

    /// Lnori volumes are loaded for a NOVEL-format title (`loadDetail`);
    /// while they load the list shows a spinner rather than the empty
    /// chapter list MangaDex would answer for a novel.
    private var isNovel: Bool {
        guard let details = model.selectedMediaDetails else { return false }
        return details.format?.uppercased() == "NOVEL" || !model.novelVolumes.isEmpty
    }

    private var listLabel: String {
        if isNovel { return "Volumes" }
        if isManga { return "Chapters" }
        return "Episodes"
    }

    private var hasTrailer: Bool {
        guard let details = model.selectedMediaDetails, let id = details.trailerId else { return false }
        return TrailerPlayer.embedURL(site: details.trailerSite, videoId: id) != nil
    }

    @State private var section: Section = .episodes
    @State private var synopsisExpanded = false
    // `AppModel.isLnoriEnabled` owns the reader and the default (off);
    // `@AppStorage` needs a literal here, so the two must agree.
    @AppStorage("anicat_lnori_enabled") private var lnoriEnabled: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let details = model.selectedMediaDetails {
                    header(details)

                    // Side by side: the trailer alone sat in a band of its
                    // own under the synopsis, a full row for a 12pt word.
                    if (!isManga && !isNovel) || hasTrailer {
                        HStack(spacing: 10) {
                            if !isManga, !isNovel {
                                watchButton
                            }
                            trailerButton(details)
                        }
                        .padding(.horizontal, 16)
                    }

                    overview(details)

                    tabStrip

                    switch section {
                    case .episodes:
                        if isNovel { volumeList(details) } else if isManga { chapterList(details) } else { episodeList }
                    case .cast: castGrid
                    case .more: more(details)
                    }
                } else if let message = model.errorMessage {
                    // Without this the page span forever on a failed fetch:
                    // the push happens at tap time, so a detail that never
                    // arrives leaves a spinner with nothing behind it, which
                    // is exactly what an AniList outage looks like here.
                    VStack(spacing: 8) {
                        Text("Could not load this title")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(SumiTheme.foreground)
                        Text(message)
                            .font(.system(size: 12.5))
                            .foregroundStyle(SumiTheme.muted)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 32)
                    .padding(.top, 80)
                } else {
                    // openDetail is async and the push happens as soon as it
                    // is asked for, so this is the state between the tap and
                    // the fetch landing.
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 24)
        }
        .background(SumiTheme.background)
        // The header carries the title; a second copy in the bar above it read
        // as a stutter.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        // The item is unconditional and the menu handles the not-yet-loaded
        // case: wrapping the `ToolbarItem` itself in `if let` renders no
        // button at all, which is why list editing had no entry point.
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { listButton }
            ToolbarItem(placement: .topBarTrailing) { listMenu }
        }
        .sheet(isPresented: Binding(get: { sourceEpisode != nil }, set: { if !$0 { sourceEpisode = nil } })) {
            sourceSheet
        }
        .sheet(isPresented: $showListSheet) {
            listSheet
                .presentationDetents([.height(380)])
                .presentationDragIndicator(.visible)
        }
    }

    private static let listStatuses = ["CURRENT", "PLANNING", "COMPLETED", "PAUSED", "DROPPED"]

    /// The list status as a labelled button, not a picker buried in "...":
    /// a viewer could not see from the page whether a title was on their
    /// list at all.
    @ViewBuilder
    private var listButton: some View {
        let status = model.selectedMediaDetails?.listStatus
        // AniList statuses only: a film or series is on the TMDB watchlist,
        // which has no Planning or Paused to pick from.
        if model.currentDetailCatalog == .anilist {
        Button { showListSheet = true } label: {
            Text(status.map { Self.listStatus($0, reading: isManga || isNovel) } ?? "Add to list")
                .font(.system(size: 15, weight: .semibold))
        }
        .disabled(model.selectedMediaDetails == nil || !model.isSignedIn)
        }
    }

    private var listSheet: some View {
        let current = model.selectedMediaDetails?.listStatus
        return VStack(alignment: .leading, spacing: 0) {
            Text("List status")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(SumiTheme.foreground)
                .padding(.horizontal, 20)
                .padding(.top, 24)
                .padding(.bottom, 8)
            ForEach(Self.listStatuses, id: \.self) { status in
                Button {
                    showListSheet = false
                    guard status != current else { return }
                    Task { await model.updateListEntry(status: status) }
                } label: {
                    HStack {
                        Text(Self.listStatus(status, reading: isManga || isNovel))
                            .font(.system(size: 16))
                            .foregroundStyle(SumiTheme.foreground)
                        Spacer()
                        if status == current {
                            Image(anicat: "checkmark")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(SumiTheme.indigo)
                        }
                    }
                    .padding(.horizontal, 20)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SumiTheme.background)
    }

    /// Favourite and share, behind the bar's "...". The list status has its
    /// own labelled button beside it.
    @ViewBuilder
    private var listMenu: some View {
        let details = model.selectedMediaDetails
        Menu {
            Button {
                Task { await model.toggleFavourite() }
            } label: {
                Label(details?.isFavourite == true ? "Remove from favourites" : "Add to favourites",
                      anicat: details?.isFavourite == true ? "heart.fill" : "heart")
            }
            // Not for Films & TV: `details.id` is a TMDB id there, and the
            // AniList address built below opened an unrelated title or a 404.
            if let details, model.appMode != .cinema {
                // The AniList page, which is the one address everyone can
                // open; the app's own `anicat://` link means nothing to
                // someone without it.
                ShareLink(item: URL(string: "https://anilist.co/\(isManga ? "manga" : "anime")/\(details.id)")!,
                          subject: Text(details.title)) {
                    Label("Share", anicat: "square.and.arrow.up")
                }
            }
        } label: {
            Image(anicat: "ellipsis.circle")
        }
        .disabled(details == nil)
    }

    /// Chapters open the reader (`MangaReaderView`, mounted by
    /// `RootTabView`); a long press downloads or removes the download. The
    /// offline state comes from the same dictionary the Mac's rows read.
    @ViewBuilder
    private func chapterList(_ details: HeroBanner.Details) -> some View {
        if model.selectedMangaChapters.isEmpty {
            Text(model.isLoading ? "Looking for chapters..." : "No chapters found.")
                .font(.system(size: 13))
                .foregroundStyle(SumiTheme.muted)
                .padding(.horizontal, 16)
                .padding(.top, 24)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(model.selectedMangaChapters) { chapter in
                    let offline = model.chapterOfflineStates[chapter.id] ?? .none
                    Button {
                        Task {
                            await model.openReader(
                                title: details.title, chapter: chapter,
                                allChapters: model.selectedMangaChapters, anilistId: details.id)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Text("Ch \(chapter.number)")
                                .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                                .foregroundStyle(SumiTheme.indigo)
                                .frame(width: 64, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chapter.title.isEmpty ? "Chapter \(chapter.number)" : chapter.title)
                                    .font(.system(size: 14))
                                    .foregroundStyle(SumiTheme.foreground)
                                    .lineLimit(1)
                                if let group = chapter.scanlationGroup, !group.isEmpty {
                                    Text(group)
                                        .font(.system(size: 12)).monospacedDigit()
                                        .foregroundStyle(SumiTheme.muted)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            offlineGlyph(offline)
                        }
                        .padding(.leading, 16)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .rowActions { chapterActions(chapter, offline: offline) }
                    Divider().overlay(SumiTheme.border)
                }
            }
        }
    }

    /// Light novel volumes from Lnori: a tap opens the volume in the novel
    /// reader, a long press keeps it (one JSON document, see
    /// `novel_offline.rs`) or removes it.
    @ViewBuilder
    private func volumeList(_ details: HeroBanner.Details) -> some View {
        if !lnoriEnabled {
            // The reason and the switch on one card, so turning it on is
            // not a trip to Settings and back. `loadLightNovelVolumes`
            // returns before the network while it is off and lists only
            // what is already downloaded.
            VStack(alignment: .leading, spacing: 10) {
                Text("Official volumes come from a third-party site that hosts licensed light novels. It is off until you turn it on.")
                    .font(.system(size: 13))
                    .foregroundStyle(SumiTheme.muted)
                Toggle("Official volumes", isOn: $lnoriEnabled)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(SumiTheme.foreground)
                Text("Web novels from Syosetu are unaffected.")
                    .font(.system(size: 12))
                    .foregroundStyle(SumiTheme.muted)
            }
            .padding(16)
            .background(SumiTheme.card, in: SumiRect(cornerRadius: SumiTheme.radiusMd))
            .padding(.horizontal, 16)
            .padding(.top, 8)
            // Downloaded volumes stay listed under the card: they are read
            // from disk and never reach the site the switch is about.
            if !model.novelVolumes.isEmpty {
                volumeRows(details)
            }
        } else if model.novelVolumes.isEmpty {
            if model.isLoadingNovelVolumes {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 32)
            } else {
                Text("No volumes found for this title.")
                    .font(.system(size: 13))
                    .foregroundStyle(SumiTheme.muted)
                    .padding(.horizontal, 16)
                    .padding(.top, 24)
            }
        } else {
            volumeRows(details)
        }
    }

    /// The volume rows, shared by the "off" branch (downloaded volumes
    /// only, read from disk) and the normal list.
    @ViewBuilder
    private func volumeRows(_ details: HeroBanner.Details) -> some View {
        let states = model.novelVolumeStates
        LazyVStack(spacing: 0) {
            ForEach(model.novelVolumes, id: \.url) { volume in
                let offline = states[volume.url] ?? .none
                Button {
                    model.openLightNovelVolume(bookURL: volume.url, title: volume.title, catalogId: details.id)
                } label: {
                    HStack(spacing: 12) {
                        // `index` is already 1-based from the engine; +1 showed
                        // "Vol 2" beside "Volume 1".
                        Text("Vol \(volume.index)")
                            .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(SumiTheme.indigo)
                            .frame(width: 64, alignment: .leading)
                        Text(volume.volumeName ?? volume.title)
                            .font(.system(size: 14))
                            .foregroundStyle(SumiTheme.foreground)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        offlineGlyph(offline)
                    }
                    .padding(.leading, 16)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .rowActions {
                    switch offline {
                    case .stored:
                        Button(role: .destructive) { model.deleteNovelVolumeDownload(volume) } label: {
                            Label("Remove Download", anicat: "trash")
                        }
                    case .downloading, .exporting:
                        EmptyView()
                    default:
                        Button { model.downloadNovelVolume(volume) } label: {
                            Label("Download", anicat: "arrow.down.circle")
                        }
                    }
                }
                Divider().overlay(SumiTheme.border)
            }
        }
    }

    @ViewBuilder
    private func offlineGlyph(_ state: MediaDetailView.ChapterOfflineState) -> some View {
        switch state {
        case .stored:
            Image(anicat: "arrow.down.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(SumiTheme.indigo)
        case .downloading, .exporting:
            ProgressView().controlSize(.small)
        case .failed:
            Image(anicat: "exclamationmark.circle")
                .font(.system(size: 14))
                .foregroundStyle(SumiTheme.warning)
        case .none:
            EmptyView()
        }
    }

    @ViewBuilder
    private func downloadGlyph(_ state: MediaDetailView.EpisodeDownloadState?) -> some View {
        switch state {
        case .done?:
            Image(anicat: "arrow.down.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(SumiTheme.indigo)
        case .downloading(let percent)?:
            Text("\(Int(percent))%")
                .font(.system(size: 12)).monospacedDigit()
                .foregroundStyle(SumiTheme.muted)
        case .failed?:
            Image(anicat: "exclamationmark.circle")
                .font(.system(size: 14))
                .foregroundStyle(SumiTheme.warning)
        case .queued?:
            Image(anicat: "hourglass")
                .font(.system(size: 14))
                .foregroundStyle(SumiTheme.muted)
        case .notStarted?, nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private var episodeList: some View {
        if model.selectedEpisodes.isEmpty {
            // `isDetailLoading`, not `isLoading`: loadDetail never sets the
            // latter. A fetch sleeping out AniList's 429 cooldown read as
            // "No episodes listed." on a title in the viewer's own list.
            Text(model.isDetailLoading ? "Loading episodes..." : "No episodes listed.")
                .font(.system(size: 13))
                .foregroundStyle(SumiTheme.muted)
                .padding(.horizontal, 16)
                .padding(.top, 24)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(model.selectedEpisodes) { episode in
                    Button {
                        // `resolveAndPlay`, not `playSelectedEpisode`: that
                        // one guards on `currentPlaybackCatalogId` and
                        // `playbackEpisodes`, both of which only exist once
                        // something is already playing, so from a freshly
                        // pushed page it returned silently and the tap did
                        // nothing at all. `resolveAndPlay` is what sets them,
                        // via `ensurePlaybackEpisodes`.
                        model.playGuardedByCellular { play(episode.number) }
                    } label: {
                        HStack(spacing: 0) {
                            EpisodeRow(episode: episode, resumeSeconds: resumeSeconds(for: episode.number))
                            downloadGlyph(model.downloadStates[episode.number])
                        }
                    }
                    .buttonStyle(.plain)
                    .rowActions { episodeActions(episode) }
                    Divider().overlay(SumiTheme.border)
                }
                SumiOutlineButton("Download all") {
                    model.downloadAll(episodes: model.selectedEpisodes.filter(\.isAired).map(\.number))
                }
                .accessibilityLabel("Download all episodes")
                .padding(16)
            }
        }
    }

    @ViewBuilder
    private func episodeActions(_ episode: MediaDetailView.EpisodeItem) -> some View {
        playOnMac(episode.number)
        // Same engine path as the Mac's per-row button; the
        // Downloads page under More lists the result.
        switch model.downloadStates[episode.number] {
        case .queued?, .downloading?, .done?:
            EmptyView()
        default:
            Button {
                model.startDownload(episode: episode.number)
            } label: {
                Label("Download", anicat: "arrow.down.circle")
            }
        }
        // The only way to a release when Play finds nothing: the player's
        // own list needs a player, and a failed resolve never opens one.
        Button {
            sourceReleases = nil
            sourceEpisode = episode.number
        } label: {
            Label("Choose source…", anicat: "square.stack.3d.up")
        }
        // The phone had no way to take a watch back. A
        // stream that failed on open still recorded one, and
        // the only undo lived in the Mac's History view.
        Button {
            Task { await model.setEpisodeWatched(episode.number, watched: !episode.isWatched) }
        } label: {
            episode.isWatched
                ? Label("Mark as Unwatched", anicat: "minus.circle")
                : Label("Mark as Watched", anicat: "checkmark.circle")
        }
    }

    @ViewBuilder
    private func chapterActions(_ chapter: MediaDetailView.MangaChapterItem, offline: MediaDetailView.ChapterOfflineState) -> some View {
        switch offline {
        case .stored:
            Button(role: .destructive) { model.deleteChapterDownload(chapter) } label: {
                Label("Remove Download", anicat: "trash")
            }
        case .downloading, .exporting:
            EmptyView()
        default:
            Button { model.downloadChapter(chapter) } label: {
                Label("Download", anicat: "arrow.down.circle")
            }
        }
    }

    /// Sends the episode to a Mac on the same Wi-Fi instead of playing it
    /// here. As an `anicat://` address rather than a play command of its
    /// own, so the Mac reaches the episode through `handleDeepLink` -- the
    /// same single entry point the URL scheme uses.
    ///
    /// Absent, not disabled, when no Mac is advertising: a menu item that
    /// explains itself only after being pressed is worse than one that is
    /// not there.
    private var sourceSheet: some View {
        ServerPickerView(
            isLoading: sourceReleases == nil,
            candidates: sourceReleases ?? [],
            onSelect: { name in
                guard let number = sourceEpisode else { return }
                sourceEpisode = nil
                model.playGuardedByCellular { play(number, release: name) }
            }
        )
        .task(id: sourceEpisode) {
            guard let number = sourceEpisode else { return }
            sourceReleases = await model.loadReleaseCandidates(episode: number)
        }
    }

    @ViewBuilder
    private func playOnMac(_ number: Int) -> some View {
        if let node = BonjourDiscovery.shared.discoveredMacNode,
           let details = model.selectedMediaDetails {
            Button {
                let link = DeepLink.play(id: details.id, episode: number)
                RemoteClient.shared.send(.open(link: link.url.absoluteString), to: node)
            } label: {
                Label("Play on \(node.name)", anicat: "macbook")
            }
        }
    }

    /// The page's one primary action, where a streaming app puts it: the
    /// next episode to watch, under the hero. Without it the only way to play
    /// from here was scrolling to the episode row, which is why Continue
    /// Watching used to skip the page and play on tap.
    @ViewBuilder
    private var watchButton: some View {
        let aired = model.selectedEpisodes.filter(\.isAired)
        if let first = aired.first {
            let next = aired.first { !$0.isWatched }
            // The episode with a recorded position wins over the first
            // unwatched one, as on the Mac: the engine only keeps a position
            // for an episode that was left part way, and the button has to
            // say so or the phone looks like it forgot where the viewer was.
            let resumed = model.selectedMediaDetails?.resumeEpisode.flatMap { number in
                aired.first { $0.number == number }
            }
            let target = resumed ?? next ?? first
            let label: String = {
                if let seconds = resumeSeconds(for: target.number) {
                    return "Resume Ep \(target.number)  \(PlayerController.formatTimestamp(Double(seconds), padded: false))"
                }
                if aired.count == 1 { return "Play" }
                if next == nil { return "Watch again from Ep \(first.number)" }
                if target.number == first.number, (target.progressPercent ?? 0) == 0 { return "Start watching Ep \(target.number)" }
                return "Continue Ep \(target.number)"
            }()
            Button {
                model.playGuardedByCellular { play(target.number) }
            } label: {
                Label(label, anicat: "play.fill")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .sumiPrimaryButton()
            .controlSize(.large)
        }
    }

    /// The stored position for `number`, only when it is the episode the
    /// engine kept one for.
    private func resumeSeconds(for number: Int) -> Int? {
        guard let details = model.selectedMediaDetails,
              details.resumeEpisode == number,
              let seconds = details.resumeSeconds, seconds > 0 else { return nil }
        return seconds
    }

    @ViewBuilder
    private func trailerButton(_ details: HeroBanner.Details) -> some View {
        if hasTrailer {
            Button {
                showTrailer = true
            } label: {
                Label("Trailer", anicat: "play.rectangle")
                    .fontWeight(.semibold)
            }
            .sumiSecondaryButton()
            .controlSize(.large)
            .fixedSize()
            .sheet(isPresented: $showTrailer) {
                if let id = details.trailerId {
                    TrailerPlayer(
                        site: details.trailerSite, videoId: id,
                        thumbnail: details.trailerThumbnail.flatMap(URL.init(string:)))
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .background(Color.black.ignoresSafeArea())
                    .presentationDetents([.medium, .large])
                }
            }
        }
    }

    private func play(_ number: Int, release: String? = nil) {
        guard let details = model.selectedMediaDetails else { return }
        model.activeResolveTask?.cancel()
        model.activeResolveTask = Task {
            do {
                _ = try await model.resolveAndPlay(
                    // Without this the phone resolved every film and series
                    // against AniList: `catalog` defaults to `.anilist`, and
                    // a TMDB id handed to the anime catalog matches nothing,
                    // so a press of Play on a film did nothing at all.
                    catalog: model.playbackCatalogForOpenDetail,
                    catalogId: details.id,
                    episode: Int64(number),
                    title: details.title,
                    chosenName: release
                )
            } catch is CancellationError {
                // The viewer cancelled the "Finding a stream" overlay.
            } catch {
                // No "Failed to play episode N:" lead: `resolveAndPlay` throws a
                // `PlaybackFailure` whose description is already the sentence.
                model.errorMessage = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func header(_ details: HeroBanner.Details) -> some View {
        HStack(alignment: .top, spacing: 14) {
            // Tapping the poster opens the title's other artwork. Fixed width
            // and height together: an image with `contentMode: .fill` sized by
            // one axis reports the width that covers it, and that width became
            // the whole page's width.
            Button { showGallery = true } label: {
                CachedAsyncImage(url: details.coverURL, maxPixelSize: 300) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    SumiTheme.card
                }
                .frame(width: 92, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show more images")
            .sheet(isPresented: $showGallery) { gallery(details) }

            VStack(alignment: .leading, spacing: 5) {
                SumiTitleReveal(details.title)
                    .font(.sumiHeading(size: 20, weight: .bold))
                    .foregroundStyle(SumiTheme.foreground)
                    .lineLimit(3)
                studioLine(details)
                    .sumiRise(order: 1)
                ForEach(Array(factLines(details).enumerated()), id: \.element) { index, line in
                    Text(line)
                        .sumiTabularMono(size: 12)
                        .foregroundStyle(SumiTheme.muted)
                        .sumiRise(order: 2 + index)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        // A fresh arrival per title: the page is pushed before AniList
        // answers, and a related title opened from it reuses the header.
        .sumiArrivalScope()
        .id(details.id)
    }

    // Every credited studio is a production committee of licensors and music
    // labels; `isMain` is the animation studio, which is the only one worth a
    // line on a phone. One button per main studio: each has an AniList id and
    // a page of its own (`openStudio`).
    @ViewBuilder
    private func studioLine(_ details: HeroBanner.Details) -> some View {
        if let studios = details.studios, !studios.isEmpty {
            HStack(spacing: 8) {
                ForEach(studios.filter(\.isMain)) { studio in
                    Button { model.openStudio(id: studio.id) } label: {
                        Text(studio.name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SumiTheme.indigo)
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if let studio = details.studio {
            Text(studio)
                .font(.system(size: 13))
                .foregroundStyle(SumiTheme.foreground)
        }
    }

    /// The facts the About tab used to hold, as up to three short lines: what
    /// it is, where it stands, and the viewer's own place in it.
    private func factLines(_ details: HeroBanner.Details) -> [String] {
        let what = [
            details.format.map(MediaCard.displayFormat),
            details.episodeCount.map { "\($0) eps" },
            details.year.map(String.init)
        ].compactMap { $0 }
        let standing = [
            details.status.map(Self.mediaStatus),
            details.averageScore.map { "Score " + String(format: "%.1f", Double($0) / 10) }
        ].compactMap { $0 }
        let mine = [
            details.listStatus.map { Self.listStatus($0, reading: isManga || isNovel) },
            details.userScore.flatMap { $0 > 0 ? "Your score " + String(format: "%.1f", $0) : nil }
        ].compactMap { $0 }
        return [what, standing, mine].filter { !$0.isEmpty }.map { $0.joined(separator: " · ") }
    }

    /// The cover, the banner, the trailer's still and the episode stills, once
    /// each: the artwork AniList and the episode list already carry.
    private func galleryImages(_ details: HeroBanner.Details) -> [URL] {
        var urls: [URL?] = [details.coverURL, details.bannerURL, details.trailerThumbnail.flatMap(URL.init(string:))]
        urls += model.selectedEpisodes.prefix(12).map(\.thumbnailURL)
        var seen = Set<URL>()
        return urls.compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    private func gallery(_ details: HeroBanner.Details) -> some View {
        TabView {
            ForEach(galleryImages(details), id: \.self) { url in
                CachedAsyncImage(url: url, maxPixelSize: 1600) { image in
                    image.resizable().aspectRatio(contentMode: .fit)
                } placeholder: {
                    ProgressView().tint(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .tabViewStyle(.page)
        .background(Color.black.ignoresSafeArea())
        .presentationDragIndicator(.visible)
    }

    /// Plain text tabs with an underline, not the stock segmented control the
    /// owner rejected as not fitting the app.
    private var tabStrip: some View {
        HStack(spacing: 24) {
            ForEach(Section.allCases) { tab in
                let selected = section == tab
                Button {
                    withAnimation(.snappy) { section = tab }
                } label: {
                    VStack(spacing: 6) {
                        Text(tab == .episodes ? listLabel : tab.rawValue)
                            .font(.system(size: 15, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? SumiTheme.foreground : SumiTheme.muted)
                        Rectangle()
                            .fill(selected ? SumiTheme.indigo : Color.clear)
                            .frame(height: 2)
                    }
                    .frame(minHeight: 40, alignment: .bottom)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SumiTheme.muted.opacity(0.2)).frame(height: 0.5)
        }
    }

    @ViewBuilder
    private func overview(_ details: HeroBanner.Details) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let next = details.nextEpisodeText, !next.isEmpty {
                Text(next)
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(SumiTheme.indigo)
            }

            if let synopsis = details.synopsis, !synopsis.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(synopsis)
                        .font(.system(size: 14))
                        .lineSpacing(4)
                        .foregroundStyle(SumiTheme.foreground.opacity(0.85))
                        .lineLimit(synopsisExpanded ? nil : 4)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(synopsisExpanded ? "Show less" : "Read more") {
                        withAnimation(.snappy) { synopsisExpanded.toggle() }
                    }
                    .font(.system(size: 12, weight: .semibold))
                }
            }

            if !details.genres.isEmpty {
                details.genres.dropFirst().reduce(Text(details.genres[0]).foregroundStyle(SumiTheme.muted)) { (line: Text, genre: String) -> Text in
                    line + Text(" / ").foregroundStyle(SumiTheme.muted.opacity(0.4)) + Text(genre).foregroundStyle(SumiTheme.muted)
                }
                .font(.system(size: 13))
            }

        }
        .padding(.horizontal, 16)
    }

    /// Every character with their voice actor, two across. A tap opens the
    /// character page (`PersonPageView` over the tabs); the actor is
    /// reachable from there.
    @ViewBuilder
    private var castGrid: some View {
        if model.selectedCharacters.isEmpty {
            Text(model.isLoading ? "Loading cast..." : "No cast listed.")
                .font(.system(size: 13))
                .foregroundStyle(SumiTheme.muted)
                .padding(.horizontal, 16)
                .padding(.top, 24)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], alignment: .leading, spacing: 14) {
                ForEach(model.selectedCharacters) { character in
                    Button { model.openCharacter(id: character.id) } label: {
                        castCard(character)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// Related titles, recommendations and the AniList threads, in that
    /// order: the first two are what the Mac's Related and More tabs hold,
    /// the third its Discussions tab. Threads open over the page.
    @ViewBuilder
    private func more(_ details: HeroBanner.Details) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            if details.prequel != nil || details.sequel != nil {
                VStack(alignment: .leading, spacing: 8) {
                    metaLabel("Seasons")
                    if let prequel = details.prequel { relationRow("Previous", prequel) }
                    if let sequel = details.sequel { relationRow("Next", sequel) }
                }
            }
            if !model.selectedRelations.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    metaLabel("Related")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], alignment: .leading, spacing: 14) {
                        ForEach(model.selectedRelations) { item in
                            let relation = item.relationType.replacingOccurrences(of: "_", with: " ").lowercased()
                            posterCard(
                                id: item.id, title: item.title, cover: item.coverURL,
                                caption: relation.prefix(1).uppercased() + relation.dropFirst())
                        }
                    }
                }
            }
            if !model.selectedRecommendations.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    metaLabel("More like this")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], alignment: .leading, spacing: 14) {
                        ForEach(model.selectedRecommendations) { item in
                            posterCard(id: item.id, title: item.title, cover: item.coverURL)
                        }
                    }
                }
            }
            if !model.selectedDiscussions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    metaLabel("Discussions")
                    ForEach(model.selectedDiscussions) { thread in
                        Button { model.openThread(id: thread.id) } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(thread.title)
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(SumiTheme.foreground)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text("\(thread.authorName ?? "AniList") \u{00B7} \(thread.replyCount) \(thread.replyCount == 1 ? "reply" : "replies")")
                                        .font(.system(size: 12)).monospacedDigit()
                                        .foregroundStyle(SumiTheme.muted)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Image(anicat: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(SumiTheme.muted)
                            }
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().overlay(SumiTheme.border)
                    }
                }
            }
            if model.selectedRelations.isEmpty, model.selectedRecommendations.isEmpty,
               model.selectedDiscussions.isEmpty, details.prequel == nil, details.sequel == nil {
                Text("Nothing related yet.")
                    .font(.system(size: 13))
                    .foregroundStyle(SumiTheme.muted)
                    .padding(.top, 8)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    @ViewBuilder
    private func relationRow(_ role: String, _ relation: HeroBanner.Details.Relation) -> some View {
        Button {
            Task { await model.openDetail(id: relation.id, title: relation.title, coverURL: relation.coverURL) }
        } label: {
            HStack(spacing: 10) {
                Color.clear
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .overlay {
                        CachedAsyncImage(url: relation.coverURL, maxPixelSize: 160) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: { SumiTheme.card }
                    }
                    .frame(width: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(role)
                        .font(.system(size: 9.5, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(SumiTheme.muted)
                    Text(relation.title)
                        .font(.system(size: 13))
                        .foregroundStyle(SumiTheme.foreground)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(anicat: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SumiTheme.muted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// A character and, when AniList has one, the actor who voices them.
    /// Both faces on one card: the pairing is the information, and two
    /// separate rows would make the reader match them up by position.
    @ViewBuilder
    private func castCard(_ character: MediaDetailView.CharacterItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: -10) {
                circleImage(character.imageURL, size: 46)
                if let actor = character.voiceActorImageURL {
                    circleImage(actor, size: 46)
                        .overlay(Circle().stroke(SumiTheme.background, lineWidth: 2))
                }
            }
            Text(character.name)
                .font(.system(size: 12))
                .foregroundStyle(SumiTheme.foreground)
                .lineLimit(1)
            Text(character.voiceActorName ?? character.role.capitalized)
                .font(.system(size: 12)).monospacedDigit()
                .foregroundStyle(SumiTheme.muted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func circleImage(_ url: URL?, size: CGFloat) -> some View {
        CachedAsyncImage(url: url, maxPixelSize: 160) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: { SumiTheme.card }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    @ViewBuilder
    private func posterCard(id: Int64, title: String, cover: URL?, caption: String? = nil) -> some View {
        Button {
            Task { await model.openDetail(id: id, title: title, coverURL: cover) }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Color.clear
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .overlay {
                        CachedAsyncImage(url: cover, maxPixelSize: 300) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: { SumiTheme.card }
                    }
                    .frame(width: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                if let caption {
                    Text(caption)
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(SumiTheme.indigo)
                        .lineLimit(1)
                }
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(SumiTheme.foreground)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
            .frame(width: 96, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func metaLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold)).monospacedDigit()
            .foregroundStyle(SumiTheme.muted)
    }

    /// The show's own airing status. Kept apart from `listStatus` because
    /// AniList's two vocabularies collide: one map for both put CURRENT and
    /// RELEASING on the same case, so a title the viewer was *watching* read
    /// "On your list: Airing".
    static func mediaStatus(_ raw: String) -> String {
        switch raw {
        case "RELEASING": return "Airing"
        case "FINISHED": return "Finished"
        case "NOT_YET_RELEASED": return "Unaired"
        case "CANCELLED": return "Cancelled"
        case "HIATUS": return "On hiatus"
        default: return raw.capitalized
        }
    }

    /// Where the title sits on the viewer's own list.
    /// `reading` for manga and novels: AniList's CURRENT and REPEATING are
    /// one status for both, and a manga on the list read "Watching".
    static func listStatus(_ raw: String, reading: Bool = false) -> String {
        switch raw {
        case "CURRENT": return reading ? "Reading" : "Watching"
        case "PLANNING": return "Planning"
        case "COMPLETED": return "Completed"
        case "PAUSED": return "Paused"
        case "DROPPED": return "Dropped"
        case "REPEATING": return reading ? "Rereading" : "Rewatching"
        default: return raw.capitalized
        }
    }

    private struct EpisodeRow: View {
        let episode: MediaDetailView.EpisodeItem
        var resumeSeconds: Int? = nil

        var body: some View {
            HStack(spacing: 12) {
                ZStack {
                    CachedAsyncImage(url: episode.thumbnailURL, maxPixelSize: 200) { image in
                        image.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: {
                        SumiTheme.card
                    }
                    .frame(width: 64, height: 40)
                    .clipped()
                    if episode.isWatched {
                        Color.black.opacity(0.45)
                        Image(anicat: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 64, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                // `lineLimit(1)` truncates the drawing, not the layout: the
                // row still asked for the full width of the longest episode
                // title, the stack took the widest row as its own width, and
                // the whole page centred on that — the left half rendered off
                // the screen. The explicit frame is what makes it truncate.
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ep \(episode.number)\(episode.title.isEmpty ? "" : " · \(episode.title)")")
                        .font(.system(size: 14))
                        .foregroundStyle(episode.isWatched ? SumiTheme.muted : SumiTheme.foreground)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let runtime = episode.runtimeMinutes {
                        Text(resumeSeconds.map { "\(runtime) min  ·  Resume \(PlayerController.formatTimestamp(Double($0), padded: false))" } ?? "\(runtime) min")
                            .font(.system(size: 12)).monospacedDigit()
                            .foregroundStyle(SumiTheme.muted)
                    } else if let resumeSeconds {
                        Text("Resume \(PlayerController.formatTimestamp(Double(resumeSeconds), padded: false))")
                            .font(.system(size: 12)).monospacedDigit()
                            .foregroundStyle(SumiTheme.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            // The whole row, not the title alone: a muted title beside a
            // full-colour still read as unwatched at a glance.
            .opacity(episode.isWatched ? 0.55 : 1)
            .contentShape(Rectangle())
        }
    }
}
/// A row's actions, reachable two ways: the long press it always had, and a
/// "..." button at the trailing edge. Behind long press alone, download,
/// mark watched and play on Mac existed only for whoever already knew.
private extension View {
    func rowActions<Actions: View>(@ViewBuilder _ actions: @escaping () -> Actions) -> some View {
        HStack(spacing: 0) {
            self
            Menu {
                actions()
            } label: {
                Image(anicat: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SumiTheme.muted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More actions")
            .padding(.trailing, 6)
        }
        .contextMenu { actions() }
    }
}
#endif
