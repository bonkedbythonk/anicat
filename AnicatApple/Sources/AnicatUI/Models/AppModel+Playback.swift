// AppModel, playback domain: starting and stopping an episode, the player's
// callbacks, the once-a-second position tick and everything it drives
// (progress recording, AniList advance, auto-next, the N+1 preload), the
// Now Playing tile and the sleep assertion, downloads.

import Foundation
import SwiftUI
import Observation
import AnicatCoreKit

extension AppModel {
    public func cancelResolve() {
        activeResolveTask?.cancel()
        activeResolveTask = nil
        // Not left to `resolveAndPlay`'s own exit: the FFI call it waits on
        // cannot be cancelled (uniffi's Swift bridge polls the Rust future to
        // completion), so that exit comes whenever the engine returns, and
        // until then the poller wrote the line straight back under a spinner
        // the viewer had just dismissed.
        activeResolvePoller?.cancel()
        activeResolvePoller = nil
        cancelOpeningWatchdog()
        resolveStartedAt = nil
        isLoading = false
        playerController.resolveStatus = nil
        playerController.resolveElapsedSeconds = nil
    }

    /// Starts a play as `activeResolveTask`, cancelling the one before it.
    /// The resolve overlay's Cancel cancels whatever task sits there; Next,
    /// Previous, an episode pick and auto-next ran untracked, so Cancel
    /// stopped an older task and two resolves raced to name the episode.
    func startPlay(_ work: @escaping @MainActor () async -> Void) {
        activeResolveTask?.cancel()
        activeResolveTask = Task { await work() }
    }

    // These four dedup flags only mean anything scoped to "the episode
    // currently loaded" — `resolveAndPlay` resets them for the episode
    // starting, `stopPlayback` for the one ending. They used to be reset by
    // hand at each site, and `stopPlayback` had dropped
    // `hasAdvancedAniListForCurrentEpisode` from its half (masked in
    // practice only because the next `resolveAndPlay` always resets it
    // before it's read again). One call at each site makes "new episode
    // session = all four reset" structural instead of something to remember
    // per flag.
    func resetPerEpisodeDedupState(discordPaused: Bool?) {
        lastRecordedSecond = -1
        lastDiscordPaused = discordPaused
        hasAdvancedAniListForCurrentEpisode = false
        nextSeasonOffer = nil
        hasAutoAdvancedEpisode = false
        hasLoggedAutoNextGates = false
        hasPreloadedNextEpisode = false
        hasSearchedStoredEnding = false
        hasBootstrappedOpening = false
        hasQueuedWatchedDownloadRemoval = false
        // Fifth flag, same rule: the countdown card's "cancelled" is scoped
        // to one episode, and a cancel that survived into the next one would
        // silently disable auto-next for the rest of the binge.
        playerController.nextEpisodeCountdown.reset()
    }

    /// Puts back the episode identity `resolveAndPlay` wrote on its way in,
    /// after a resolve that never produced a stream.
    ///
    /// The per-episode dedup flags are *claimed*, not reset: the episode
    /// still on screen is the one that was already advanced on AniList,
    /// already preloaded from, and already auto-advanced out of. Left clear,
    /// the next position tick (a second later, still past the auto-next mark
    /// because the file never changed) fired auto-next again, and again, for
    /// as long as the episode ran.
    func restorePlaybackIdentity(
        _ previous: (
            catalog: FfiCatalog,
            catalogId: Int64?,
            episode: Int64?,
            title: String?,
            playerTitle: String,
            episodeNumber: Int,
            episodeTitle: String,
            releaseName: String?,
            wasPlaying: Bool
        )
    ) {
        guard previous.wasPlaying else { return }
        currentPlaybackCatalog = previous.catalog
        currentPlaybackCatalogId = previous.catalogId
        currentPlaybackEpisode = previous.episode
        currentPlaybackTitle = previous.title
        playerController.title = previous.playerTitle
        playerController.episodeNumber = previous.episodeNumber
        playerController.episodeTitle = previous.episodeTitle
        playerController.currentReleaseName = previous.releaseName
        hasAdvancedAniListForCurrentEpisode = true
        hasAutoAdvancedEpisode = true
        hasPreloadedNextEpisode = true
        updateEpisodeNavigationState()
        syncPlaybackSession()
    }

    /// The catalog name Handoff carries. A bare id names three different
    /// titles across the catalogs, so the receiving device needs this to know
    /// which one was playing.
    nonisolated static func handoffCatalog(_ catalog: FfiCatalog) -> String {
        switch catalog {
        case .tmdbMovie: return "tmdb_movie"
        case .tmdbTv: return "tmdb_tv"
        default: return "anilist"
        }
    }

    func playFeedback(_ moment: AppHaptics.Moment) {
        AppHaptics.play(moment)
    }

    func setupPlayerCallbacks() {
        playerController.onPositionChange = { [weak self] currentTime, duration in
            self?.handlePlaybackPositionChange(currentTime: currentTime, duration: duration)
        }
        playerController.onPlayingStateChange = { [weak self] _ in
            self?.syncPlaybackSession()
        }
        nowPlaying.attach(to: playerController)
        playerController.onPlaybackStopped = { [weak self] in
            self?.stopPlayback()
        }
        playerController.onPlaybackFailed = { [weak self] message in
            self?.handlePlaybackFailure(message)
        }
        playerController.onNextEpisode = { [weak self] in
            Task { @MainActor in self?.startPlay { await self?.playAdjacentEpisode(offset: 1) } }
        }
        playerController.onFetchTorrentDetails = { [weak self] completion in
            Task { @MainActor [weak self] in
                guard let self, let engine = self.engine else { return }
                // `engineIOQueue`, like every other synchronous FFI read
                // during playback: never on the main thread.
                self.engineIOQueue.async {
                    let rows = Self.torrentDetailRows(engine.playingTorrentStats())
                    Task { @MainActor in completion(rows) }
                }
            }
        }
        playerController.onRefreshStreamURL = { [weak self] completion in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // `activeStreamURL` itself, not only what mpv loads: the
                // surface is handed this URL on every SwiftUI update and
                // would load the dead port again on the next one.
                if let port = try? await self.engine?.streamPort(),
                   let url = self.activeStreamURL,
                   var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                   parts.host == "127.0.0.1", parts.port != Int(port) {
                    parts.port = Int(port)
                    if let moved = parts.url { self.activeStreamURL = moved }
                }
                completion(self.activeStreamURL?.absoluteString)
            }
        }
        playerController.onFetchSwarmSummary = { [weak self] completion in
            Task { @MainActor [weak self] in
                guard let self, let engine = self.engine else { return completion(nil) }
                self.engineIOQueue.async {
                    let line = Self.swarmSummary(engine.playingTorrentStats())
                    Task { @MainActor in completion(line) }
                }
            }
        }
        playerController.onPreviousEpisode = { [weak self] in
            Task { @MainActor in self?.startPlay { await self?.playAdjacentEpisode(offset: -1) } }
        }
        playerController.onSelectEpisode = { [weak self] number in
            Task { @MainActor in self?.startPlay { await self?.playSelectedEpisode(number) } }
        }
        playerController.onListReleases = { [weak self] completion in
            Task { @MainActor in
                guard let self else { return completion([], nil) }
                do {
                    completion(try await self.playbackReleaseCandidates(), nil)
                } catch {
                    completion([], error.localizedDescription)
                }
            }
        }
        playerController.onRecordTrackMemory = { [weak self] memory in
            Task { @MainActor in self?.recordTrackMemory(memory) }
        }
        playerController.onReloadForAudioLanguage = { [weak self] preferDub in
            self?.reloadCurrentEpisodeForAudioLanguage(preferDub: preferDub)
        }
        playerController.onAudioChecked = { [weak self] preferDub, lacks in
            self?.audioWasChecked(preferDub: preferDub, lacks: lacks)
        }
        playerController.onRejectRelease = { [weak self] in
            self?.rejectPlayingRelease()
        }
        playerController.onSelectRelease = { [weak self] name in
            // Through `activeResolveTask`, like the detail page's own play
            // path: the "Finding a stream" overlay this raises has a Cancel
            // button, and that button cancels whatever task is parked
            // there. Left unset it would have cancelled the previous play's
            // task, hidden the overlay, and let this resolve land anyway.
            self?.startPlay { [weak self] in
                await self?.switchRelease(to: name)
            }
        }
    }

    /// The same "Stream Servers" list the detail page offers, for the
    /// episode that is *playing*. Keyed on `currentPlayback*` rather than
    /// `selectedMediaDetails`, which is the open page: a play from the Up
    /// Next shelf opens no page at all, and the mini-player lets another
    /// title's page be opened mid-episode. Throws rather than answering
    /// with an empty list, because "the indexers returned nothing" and
    /// "the search failed" are not the same thing to show.
    public func playbackReleaseCandidates() async throws -> [MediaDetailView.ReleaseCandidateItem] {
        guard let engine, let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode else { return [] }
        let choices = try await engine.listReleaseCandidates(
            catalog: currentPlaybackCatalog,
            catalogId: catalogId,
            episode: episode,
            title: currentPlaybackTitle
        )
        // Read once here, beside the list it tags, and only if the episode
        // is still the one the list was asked for: the search above is a
        // live wave across three indexers, and Next can land mid-flight.
        if currentPlaybackCatalogId == catalogId, currentPlaybackEpisode == episode {
            let catalog = currentPlaybackCatalog
            let preferDub = UserDefaults.standard.string(forKey: "anicat_sub_dub") == "Dubbed"
            let remembered = await engineIO {
                engine.rememberedReleaseName(catalog: catalog, catalogId: catalogId, episode: episode, preferDub: preferDub)
            }
            if currentPlaybackCatalogId == catalogId, currentPlaybackEpisode == episode {
                playerController.rememberedReleaseName = remembered
            }
        }
        return choices.map {
            MediaDetailView.ReleaseCandidateItem(
                name: $0.name, seeders: Int($0.seeders), isDub: $0.isDub,
                seedersKnown: $0.seedersKnown, sizeBytes: $0.sizeBytes.map { Int64(clamping: $0) },
                isOther: $0.isOther
            )
        }
    }

    /// Replays the current episode from a different release, where the
    /// viewer had got to.
    /// "Block & find another": the release playing is rejected for this title and
    /// the episode is found again from its start. Names decide which file a
    /// release is, and a name can lie; this is the way out when one did.
    public func rejectPlayingRelease() {
        guard let engine, let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode else { return }
        let catalog = currentPlaybackCatalog
        startPlay { [weak self] in
            let rejected: String?
            do {
                rejected = try await engine.rejectPlayingRelease(catalog: catalog, catalogId: catalogId, episode: episode)
            } catch {
                self?.errorMessage = "Could not reject this release: \(error.localizedDescription)"
                return
            }
            guard let self, self.currentPlaybackCatalogId == catalogId, self.currentPlaybackEpisode == episode else { return }
            guard let rejected else {
                self.playerController.flashHUD("No release on record for this episode", symbol: "exclamationmark.triangle")
                return
            }
            print("[verify] rejected '\(rejected)' for \(catalogId) ep \(episode)")
            self.playerController.flashHUD("Release rejected, finding another", symbol: "arrow.triangle.2.circlepath")
            do {
                _ = try await self.resolveAndPlay(
                    catalog: catalog,
                    catalogId: catalogId,
                    episode: episode,
                    title: self.currentPlaybackTitle,
                    fromStart: true,
                    forceNewFile: true
                )
            } catch is CancellationError {
            } catch {
                self.errorMessage = error.localizedDescription
                self.playFeedback(.error)
            }
        }
    }

    public func switchRelease(to releaseName: String) async {
        await swapPlayingFile(chosenName: releaseName, forceNewFile: false)
    }

    /// Puts a different file behind the player without closing it.
    ///
    /// Shared by the release picker and by the Sub/Dub row's "find a dub of
    /// this episode": both are the same move -- resolve this episode again
    /// under different terms and hand mpv the new URL. The player view stays
    /// mounted throughout (`activeStreamURL` never goes nil), so this is a
    /// file swap, not a close and reopen.
    func swapPlayingFile(chosenName: String?, forceNewFile: Bool) async {
        guard let engine, let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode else { return }
        let previousURL = activeStreamURL
        let resumeAt = Int64(playerController.currentTime)
        let duration = Int64(playerController.duration)
        let catalog = currentPlaybackCatalog
        // `resolveAndPlay` takes the position to open at from the registry,
        // not from the player, and the once-a-second tick that writes it
        // runs on `engineIOQueue`. Writing this one on that queue and
        // waiting for it puts it behind any tick already in flight and in
        // front of the read; written inline on this actor instead, a tick
        // queued a moment ago could land after it and rewind the switch to
        // wherever that tick had been.
        if resumeAt > 0 {
            await withCheckedContinuation { continuation in
                engineIOQueue.async {
                    try? engine.recordProgress(
                        catalog: catalog,
                        catalogId: catalogId,
                        episodeNumber: episode,
                        stopTime: resumeAt,
                        duration: duration
                    )
                    continuation.resume()
                }
            }
        }
        do {
            _ = try await resolveAndPlay(
                catalog: catalog,
                catalogId: catalogId,
                episode: episode,
                title: currentPlaybackTitle,
                chosenName: chosenName,
                forceNewFile: forceNewFile
            )
            // A chosen release that resolves back to the stream already
            // playing hands `MpvSurface.loadFile` a URL it has, so it opens
            // no file and no MPV_EVENT_FILE_LOADED arrives to lower the
            // gate `resolveAndPlay` raised — every position tick from here
            // on would be dropped as the outgoing file's.
            if activeStreamURL == previousURL {
                playerController.awaitingNewFile = false
            }
        } catch is CancellationError {
            // Cancel on the resolve overlay, not a failure.
        } catch {
            // No "Failed to switch release:" lead: `resolveAndPlay` throws a
            // `PlaybackFailure` whose description is already the sentence
            // to show, and a second lead in front of it read as two errors.
            errorMessage = error.localizedDescription
            playFeedback(.error)
        }
    }

    /// Looks for the playing episode in the language the viewer pressed, from
    /// where they are. Pressing Sub or Dub on a file that carries the language
    /// is a track switch and never gets here; this is the other case, a file
    /// with no such track, which used to end at a note and a button.
    public func reloadCurrentEpisodeForAudioLanguage(preferDub: Bool) {
        recoverMissingAudio(preferDub: preferDub, userInitiated: true)
    }

    /// A file just opened. One that carries the standing Sub/Dub language
    /// ends the search for one; one that does not starts it, once per release.
    func audioWasChecked(preferDub: Bool, lacks: Bool) {
        // Films and TV have no sub/dub split, and a download or a local file
        // has no release to swap for another.
        guard currentPlaybackCatalog == .anilist,
              let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode else { return }
        let key = AudioRecovery.Key(catalogId: catalogId, episode: episode, preferDub: preferDub)
        PlayerLog.write("[audio] checked \(catalogId) ep \(episode): wants \(preferDub ? "dub" : "sub"), file \(lacks ? "lacks it" : "has it")")
        if lacks {
            recoverMissingAudio(preferDub: preferDub, userInitiated: false)
        } else {
            audioRecovery.settle(key)
        }
    }

    /// The playing release has no audio track in the language wanted. Tells
    /// the engine, which remembers it for this title and that language and
    /// answers whether another release is worth fetching, then swaps the file
    /// in place from the current position.
    ///
    /// `userInitiated` is a press on Sub or Dub: it always gets a search. The
    /// other caller is a file that just loaded wrong, and the engine declines
    /// that one when the release never claimed a dub (a show with no dub
    /// plays its sub release, and reloading it finds the same Japanese) or
    /// when the same release has already been reported (nothing else exists).
    func recoverMissingAudio(preferDub: Bool, userInitiated: Bool) {
        guard let engine, let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode,
              currentPlaybackCatalog == .anilist else { return }
        let key = AudioRecovery.Key(catalogId: catalogId, episode: episode, preferDub: preferDub)
        let word = preferDub ? "dub" : "sub"
        PlayerLog.write("[audio] recover \(catalogId) ep \(episode): \(word), \(userInitiated ? "asked for" : "found on load"), attempt \(audioRecovery.count(key) + 1)")
        guard audioRecovery.begin(key, userInitiated: userInitiated) else {
            playerController.flashHUD("No \(word) found for this episode", symbol: "exclamationmark.triangle")
            return
        }
        activeResolveTask?.cancel()
        activeResolveTask = Task { [weak self] in
            guard let self else { return }
            let miss: AudioMiss?
            do {
                miss = try await engine.reportMissingAudio(
                    catalog: self.currentPlaybackCatalog,
                    catalogId: catalogId,
                    episode: episode,
                    wantedDub: preferDub,
                    automatic: !userInitiated
                )
            } catch {
                self.errorMessage = "Could not look for a \(word): \(error.localizedDescription)"
                return
            }
            guard self.currentPlaybackCatalogId == catalogId, self.currentPlaybackEpisode == episode else { return }
            PlayerLog.write("[audio] engine says \(miss.map { "retry=\($0.retry)" } ?? "nothing on record")")
            guard let miss, miss.retry else {
                // Quiet for a file that was never going to have it (a show
                // with no dub, played as subs). Said for a press, and at the
                // end of a search that did swap files and still found none.
                if userInitiated || self.audioRecovery.count(key) > 1 {
                    self.playerController.flashHUD("No \(word) found for this episode", symbol: "exclamationmark.triangle")
                }
                return
            }
            self.playerController.flashHUD("Looking for a \(word) release", symbol: "arrow.triangle.2.circlepath")
            await self.swapPlayingFile(chosenName: nil, forceNewFile: true)
            if self.errorMessage != nil {
                self.errorMessage = "No \(word) found for this episode."
            }
        }
    }

    /// Points `playbackEpisodes` at the right list for `catalogId`: the open
    /// page's list when it is the same title, otherwise a fetch (served from
    /// the engine's hour-long detail cache on any title opened recently).
    /// The fetch runs alongside the resolve rather than ahead of it, and
    /// the navigation state is recomputed when it lands.
    func ensurePlaybackEpisodes(
        for catalogId: Int64,
        engine: AnicatEngine,
        catalog: FfiCatalog = .anilist
    ) {
        if selectedMediaDetails?.id == catalogId, !selectedEpisodes.isEmpty {
            playbackEpisodes = selectedEpisodes
            playbackEpisodesCatalogId = catalogId
            playbackMalId = selectedMediaDetails?.malId
            return
        }
        guard playbackEpisodesCatalogId != catalogId || playbackEpisodes.isEmpty else { return }
        playbackEpisodes = []
        playbackEpisodesCatalogId = catalogId
        playbackCoverURL = nil
        // Cleared with the rest of the playing title's metadata, or the
        // previous title's id would be handed to AniSkip for this one until
        // the fetch below lands — the same wrong-title bug `playbackMalId`
        // exists to fix.
        playbackMalId = nil
        Task { [weak self] in
            // A film or an episode of a series has no AniList entry to ask
            // for, and `mediaDetail` would answer for whatever anime happens
            // to carry the same number.
            let fetched: MediaDetail? = catalog == .anilist
                ? try? await engine.mediaDetail(catalogId: catalogId, isManga: false)
                : try? await engine.cinemaDetail(catalog: catalog, catalogId: catalogId)
            guard let detail = fetched else { return }
            guard let self, self.currentPlaybackCatalogId == catalogId else { return }
            self.playbackEpisodes = Self.episodeItems(from: detail)
            self.playbackCoverURL = URL(string: detail.coverImage)
            self.playbackMalId = detail.malId
            self.updateEpisodeNavigationState()
            // This fetch runs alongside the resolve, so it usually lands
            // after `resolveAndPlay` has already asked once and found no id.
            // Asking again here is what makes AniSkip work for a play with
            // no page open at all.
            if let episode = self.currentPlaybackEpisode {
                self.requestAniSkipTimes(catalogId: catalogId, episode: episode)
            }
        }
    }

    /// Fetches and applies the intro/outro windows for one episode, if the
    /// playing title has a MyAnimeList id to key them by. Called twice per
    /// episode at most — once when the resolve returns and once when the
    /// detail fetch above lands — because whichever of the two knows the
    /// MAL id first should be the one that starts the request.
    func requestAniSkipTimes(catalogId: Int64, episode: Int64) {
        guard currentPlaybackCatalog == .anilist else {
            playerController.aniSkipStatus = nil
            return
        }
        // The open page counts only when it *is* this title; otherwise its
        // MAL id belongs to whatever the viewer navigated to since.
        let pageMalId = selectedMediaDetails?.id == catalogId ? selectedMediaDetails?.malId : nil
        guard let malId = playbackMalId ?? pageMalId else {
            // Was silent — "AniSkip doesn't work" with nothing to say why is
            // exactly this case: no MAL cross-reference means there was
            // never going to be a request, not that one failed. It is not
            // yet the final answer for a play with no page open: the detail
            // fetch may still be in flight, and it asks again when it lands.
            print("[AniSkip] no MAL id known for AniList id \(catalogId) — no skip times requested")
            playerController.aniSkipStatus = "No MyAnimeList id for this title, nothing to ask AniSkip"
            // A title with no MAL id is the case audio detection exists for,
            // and it used to start only from the AniSkip answer below, so
            // these titles got neither.
            if playerController.duration > 1, !playerController.awaitingNewFile {
                aniSkipAwaitingDuration = false
                startSkipDetection()
            } else {
                aniSkipAwaitingDuration = true
            }
            return
        }
        let episodeNumber = Int(episode)
        let episodeLength = playerController.duration
        // The first call lands before mpv has been handed the URL, when
        // `duration` is 0 or still the previous file's. AniSkip picks the
        // submission whose episode length is nearest the one sent, so a 0
        // (or a 1440 s value for a 1420 s encode) returned windows a few
        // seconds off the intro actually in this file. Ask again from the
        // first duration tick instead of guessing.
        guard episodeLength > 1, !playerController.awaitingNewFile else {
            aniSkipAwaitingDuration = true
            playerController.aniSkipStatus = "Waiting for the file's duration"
            return
        }
        aniSkipAwaitingDuration = false
        playerController.aniSkipStatus = "Asking AniSkip (MAL \(malId), episode \(episodeNumber), \(Int(episodeLength))s)"
        Task { [weak self] in
            let lookup = await AniSkipClient.lookup(malId: malId, episode: episodeNumber, episodeLengthSeconds: episodeLength)
            guard let self else { return }
            // The viewer may have already moved on (next/prev, closed the
            // player) by the time this lands — a stale result applied to
            // whatever's playing now would show the wrong episode's skip
            // window.
            guard self.currentPlaybackCatalogId == catalogId, self.currentPlaybackEpisode == episode else { return }
            switch lookup {
            case .found(let times):
                self.playerController.aniSkipStatus = "Found for MAL \(malId), episode \(episodeNumber)"
                self.playerController.setAniSkipTimes(times)
            case .notFound:
                self.playerController.aniSkipStatus = "No submissions for MAL \(malId), episode \(episodeNumber) (404)"
                self.playerController.setAniSkipTimes(nil)
                self.noteNoSkipTimes("No skip times for this episode")
            case .failed(let reason):
                self.playerController.aniSkipStatus = "Request failed: \(reason)"
                self.playerController.setAniSkipTimes(nil)
                self.noteNoSkipTimes("Skip times unavailable")
            }
            self.startSkipDetection()
        }
    }

    /// A short HUD line when auto-skip is on and this episode has nothing to
    /// skip with: no chapters and no AniSkip answer. Before it, a show with
    /// no community timestamps just played its opening, and the only way to
    /// learn why was the log.
    ///
    /// AniSkip is no longer the last word, so its miss no longer gets to say
    /// there are no skip times: the audio search runs after it and answers
    /// for most shows. Saying "no skip times" there was wrong every time
    /// detection then found the opening, which on a title AniSkip has never
    /// covered is the usual case. Nothing is shown while that search runs --
    /// a banner for work in progress is noise -- and
    /// `noteAudioSearchFailed` is the real end of the line.
    func noteNoSkipTimes(_ text: String) {
        guard playerController.autoSkipEnabled, playerController.skipWindows.isEmpty else { return }
        // Silent while the audio search still has a chance: the owner does
        // not want a banner for work in progress, and the old line claimed
        // an answer AniSkip was no longer entitled to give.
        guard !willSearchAudioForSkips else { return }
        playerController.flashHUD(text, symbol: "forward.circle")
    }

    /// Whether `startSkipDetection` has anything to try for this episode.
    /// Mirrors its own guards: anything it would refuse must fall through to
    /// the plain "no skip times" line rather than promise a search.
    var willSearchAudioForSkips: Bool {
        currentPlaybackCatalog == .anilist
            && currentPlaybackCatalogId != nil
            && currentPlaybackEpisode != nil
            && activeStreamURL != nil
            && playerController.duration > Self.skipHeadSeconds
    }

    /// The audio search came back empty, or could not read the file. This is
    /// the point at which the episode really has nothing to skip with.
    func noteAudioSearchFailed(_ text: String) {
        guard playerController.autoSkipEnabled, playerController.skipWindows.isEmpty else { return }
        playerController.flashHUD(text, symbol: "forward.circle")
    }

    public func playSelectedEpisode(_ number: Int) async {
        guard let catalogId = currentPlaybackCatalogId else { return }
        guard playbackEpisodes.contains(where: { $0.number == number }) else { return }
        // Same rule as everywhere else: the copy on disk, if there is one.
        if let download = finishedDownload(
            catalog: currentDetailCatalog, catalogId: catalogId, episode: number
        ) {
            await playDownloadedFile(download)
            return
        }
        do {
            _ = try await resolveAndPlay(
                catalog: currentPlaybackCatalog,
                catalogId: catalogId,
                episode: Int64(number)
            )
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
            playFeedback(.error)
        }
    }

    /// Advances or rewinds one entry in `playbackEpisodes` from whatever is
    /// currently playing.
    public func playAdjacentEpisode(offset: Int) async {
        guard let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode else { return }
        let sorted = playbackEpisodes
        guard let index = sorted.firstIndex(where: { $0.number == Int(episode) }),
              sorted.indices.contains(index + offset) else {
            print("[autonext] no episode at offset \(offset) from \(episode) in a list of \(sorted.count)")
            return
        }
        let targetIndex = index + offset
        let target = sorted[targetIndex]
        // Belt to `updateEpisodeNavigationState`'s braces: the phone's remote
        // and the player's own Next both land here, and an episode that has
        // not aired has nothing to resolve.
        guard target.isAired else {
            errorMessage = "Episode \(target.number) has not aired yet."
            playFeedback(.error)
            return
        }
        // Leaving an episode forwards is the viewer saying they are done
        // with it. Nothing else ever said so: the 85% rule fires only from a
        // playback tick, so pressing Next part-way through left the episode
        // unmarked both locally and on AniList, while auto-play-next -- which
        // fires seconds from the end, long past the line -- always marked it.
        // The same button behaved differently depending on who pressed it.
        //
        // Backwards is not a claim about anything, so Previous marks nothing.
        //
        // Only once the episode actually played: Next at 0:00 of a stream
        // that never started is leaving a dead release, not finishing an
        // episode, and marking it moved AniList for something never seen.
        if offset > 0 {
            let played = playerController.secondsActuallyPlayed
            if played >= Self.minimumPlaybackBeforeCompletionSeconds {
                AppLog.write("[progress] ep \(episode) finished by Next after \(Int(played))s played")
                markEpisodeFinished(catalogId: catalogId, episode: episode)
                queueWatchedDownloadRemoval(catalogId: catalogId, episode: episode)
            } else {
                AppLog.write("[progress] ep \(episode) left by Next after \(Int(played))s played: not marked")
            }
        }
        // Next out of a downloaded episode into another downloaded one used
        // to resolve the swarm for a file already on disk; the Downloads
        // page's own Play opens it from there, so this does too.
        let playingCatalog: MediaCard.CardCatalog = {
            switch currentPlaybackCatalog {
            case .tmdbMovie: return .tmdbMovie
            case .tmdbTv: return .tmdbTv
            case .anilist, .mangaDex: return .anilist
            }
        }()
        if let download = finishedDownload(
            catalog: playingCatalog, catalogId: catalogId, episode: target.number
        ) {
            await playDownloadedFile(download)
            return
        }
        do {
            _ = try await resolveAndPlay(
                catalog: currentPlaybackCatalog,
                catalogId: catalogId,
                episode: Int64(target.number)
            )
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
            playFeedback(.error)
        }
    }

    /// Records an episode as finished when the viewer leaves it forwards.
    ///
    /// Two writes, deliberately: the local flag is what `Stats` counts and
    /// what survives with no token, and the AniList progress is what the
    /// episode list's checkbox reads on every other device. Marking only
    /// AniList left the episode ticked in the list but absent from the
    /// statistics, which is the seam this closes.
    public func markEpisodeFinished(catalogId: Int64, episode: Int64) {
        guard let engine else { return }
        let catalog = currentPlaybackCatalog
        engineIOQueue.async {
            try? engine.markEpisodeCompleted(
                catalog: catalog, catalogId: catalogId, episodeNumber: episode
            )
        }
        guard catalog == .anilist else { return }
        Task {
            await self.advanceAniListProgress(
                catalogId: catalogId, episode: Int(episode), contiguousOnly: true
            )
        }
    }

    /// Recomputes whether the player's next/prev buttons have anywhere to
    /// go, against `playbackEpisodes` — called after every episode change
    /// and whenever that list arrives, since it (and the current position
    /// within it) is the only thing that decides it.
    func updateEpisodeNavigationState() {
        let sorted = playbackEpisodes
        playerController.episodeList = sorted
        guard let episode = currentPlaybackEpisode else {
            playerController.hasNextEpisode = false
            playerController.hasPreviousEpisode = false
            return
        }
        guard let index = sorted.firstIndex(where: { $0.number == Int(episode) }) else {
            playerController.hasNextEpisode = false
            playerController.hasPreviousEpisode = false
            return
        }
        // An unaired episode is not somewhere to go. AniList lists a whole
        // announced run the moment it is known, so a show ten episodes into a
        // twelve-episode order offered Next after the tenth, auto-next took
        // it, and the only possible answer was "No HD torrent found for
        // episode 11".
        playerController.hasNextEpisode = sorted.indices.contains(index + 1)
            && sorted[index + 1].isAired
        playerController.hasPreviousEpisode = sorted.indices.contains(index - 1)
        refreshNowPlayingMetadata()
    }

    /// Republishes the Now Playing tile from what is known right now. Runs
    /// with every navigation-state recompute because the two late arrivals
    /// (the episode title from `playbackEpisodes`, the cover from the
    /// detail fetch) both land through `updateEpisodeNavigationState`;
    /// publishing once at play time showed a bare episode number and no
    /// artwork for anything started from the Up Next shelf.
    func refreshNowPlayingMetadata() {
        guard activeStreamURL != nil, let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode else { return }
        let track = NowPlayingBridge.Track(
            title: currentPlaybackTitle ?? playerController.title,
            episodeNumber: Int(episode),
            episodeTitle: playbackEpisodes.first(where: { $0.number == Int(episode) })?.title ?? ""
        )
        let coverURL = currentPlaybackCoverURL(catalogId: catalogId)
        playerController.coverURL = coverURL
        nowPlaying.setTrack(
            track,
            elapsed: playerController.currentTime,
            duration: playerController.duration,
            rate: playerController.isPlaying ? playerController.playbackRate : 0,
            coverURL: coverURL
        )
        nowPlaying.setNavigation(
            hasNext: playerController.hasNextEpisode,
            hasPrevious: playerController.hasPreviousEpisode
        )
        // Same late arrivals as the tile: the cover and the episode count
        // land after the play started.
        publishPlaybackPresence()
    }

    private func currentPlaybackCoverURL(catalogId: Int64) -> URL? {
        let pageCover = selectedMediaDetails?.id == catalogId ? selectedMediaDetails?.coverURL : nil
        return pageCover ?? playbackCoverURL
            ?? registryCover(catalog: currentPlaybackCatalog, id: catalogId)
    }

    /// An episode or chapter name worth showing, or nil. Catalogs fill a
    /// missing name with the number itself, and "E3 · Episode 3" says it twice.
    /// Never shortened here: Discord ellipsizes a line to whatever width the
    /// card is drawn at, and a 40-character cut of ours left "The Return of
    /// the Time-Honored..." on a profile card with room to spare. The engine
    /// still caps a field at Discord's 128.
    nonisolated static func presenceEpisodeName(_ raw: String?, number: Int) -> String? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        let lower = name.lowercased()
        let placeholders = ["episode \(number)", "ep \(number)", "ep. \(number)", "chapter \(number)", "\(number)"]
        return placeholders.contains(lower) ? nil : name
    }

    /// "2h 19m", "47m"; nil until the file reports a duration.
    nonisolated static func presenceRuntime(seconds: Double) -> String? {
        guard seconds >= 60 else { return nil }
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    /// The engine numbers a series' episodes absolutely; TMDB's season
    /// breakdown turns that back into the season and the episode within it.
    nonisolated static func presenceSeasonPlace(absoluteEpisode: Int, seasons: [CinemaSeason]) -> (season: Int, episode: Int)? {
        var start = 1
        for season in seasons where season.episodeCount > 0 {
            let count = Int(season.episodeCount)
            if absoluteEpisode < start + count {
                return absoluteEpisode >= start ? (Int(season.number), absoluteEpisode - start + 1) : nil
            }
            start += count
        }
        return nil
    }

    /// Hands the playing episode to the engine's Discord presence worker.
    /// Called from every tick; the engine writes only when the profile would
    /// change (a new episode, a pause, a seek) and keeps it while presence
    /// is switched off, so this needs no gate of its own.
    func publishPlaybackPresence() {
        guard let engine, activeStreamURL != nil,
              let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode else { return }
        // A file still opening reports not playing; shown as paused, it
        // was the first thing Discord drew for every episode.
        let paused = !playerController.isPlaying && !playerController.awaitingNewFile
        if paused {
            if playbackPresenceWithdrawn { return }
            if pausePresenceTask == nil {
                // Discord has no paused state and counts up from when the
                // activity was set, so a pause left open would keep a
                // climbing clock on the profile for as long as the app ran.
                print("[discord] paused: presence withdrawn in 600s")
                pausePresenceTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(600))
                    guard !Task.isCancelled, let self else { return }
                    print("[discord] pause timer fired: presence withdrawn")
                    playbackPresenceWithdrawn = true
                    engine.discordClearPresence(source: .playback)
                }
            }
        } else {
            resetPausePresenceTimer()
        }
        let catalog = currentPlaybackCatalog
        let title = currentPlaybackTitle ?? playerController.title
        let episodeName = Self.presenceEpisodeName(
            playbackEpisodes.first(where: { $0.number == Int(episode) })?.title,
            number: Int(episode)
        )
        // The open page's facts only when the page is this title: the
        // mini-player lets another title's page open mid-episode.
        let page = selectedMediaDetails?.id == catalogId ? selectedMediaDetails : nil
        let medium: String
        let subtitle: String
        let hover: String?
        let link: (label: String, url: String)?
        switch catalog {
        case .tmdbMovie:
            medium = "a film"
            subtitle = [page?.year.map(String.init), Self.presenceRuntime(seconds: playerController.duration)]
                .compactMap { $0 }
                .joined(separator: " · ")
            hover = nil
            link = ("View on TMDB", "https://www.themoviedb.org/movie/\(catalogId)")
        case .tmdbTv:
            medium = "a TV series"
            let seasons = page?.mediaCatalog == .tmdbTv ? (cinemaExtras?.seasons ?? []) : []
            let place = Self.presenceSeasonPlace(absoluteEpisode: Int(episode), seasons: seasons)
            let code = place.map { "S\($0.season) E\($0.episode)" } ?? "E\(episode)"
            subtitle = episodeName.map { "\(code) · \($0)" } ?? (place == nil ? "Episode \(episode)" : code)
            hover = place.map { "\(title) · Season \($0.season), Episode \($0.episode)" }
            link = ("View on TMDB", "https://www.themoviedb.org/tv/\(catalogId)")
        case .anilist, .mangaDex:
            // `.mangaDex` is never a playback catalog; the enum is shared.
            medium = "anime"
            subtitle = episodeName.map { "E\(episode) · \($0)" } ?? "Episode \(episode)"
            let total = playbackEpisodes.count
            hover = total >= Int(episode) ? "\(title) · Episode \(episode) of \(total)" : nil
            link = catalog == .anilist ? ("View on AniList", "https://anilist.co/anime/\(catalogId)") : nil
        }
        engine.discordUpdate(presence: DiscordPresence(
            source: .playback,
            medium: medium,
            title: title,
            subtitle: subtitle,
            hoverText: hover,
            coverUrl: currentPlaybackCoverURL(catalogId: catalogId)?.absoluteString,
            linkLabel: link?.label,
            linkUrl: link?.url,
            positionSecs: Int64(playerController.currentTime),
            durationSecs: Int64(playerController.duration),
            paused: paused
        ))
    }

    func resetPausePresenceTimer() {
        pausePresenceTask?.cancel()
        pausePresenceTask = nil
        playbackPresenceWithdrawn = false
    }

    /// The one place that follows "is an episode playing right now": every
    /// `isPlaying` edge (`PlayerController.onPlayingStateChange`), each new
    /// stream in `resolveAndPlay`, and `stopPlayback`. Anything whose
    /// lifetime is "while video is on" hangs off this so a pause, a
    /// transition and a close cannot each forget one of them.
    func syncPlaybackSession() {
        #if os(iOS)
        // Before the early return so a closed stream also ends the session
        // and hands the route back to whatever was playing before.
        // Before the player's session, which it would otherwise share.
        syncDownloadKeepAlive()
        #endif
        #if os(iOS) || os(tvOS)
        if activeStreamURL != nil {
            AudioSessionCoordinator.shared.begin(controller: playerController)
        } else {
            AudioSessionCoordinator.shared.end()
        }
        #endif
        #if os(iOS)
        // A minimised player is a bar over the tabs, which are portrait.
        OrientationLock.apply(playerOpen: activeStreamURL != nil && !isPlayerMinimized)
        #endif
        guard activeStreamURL != nil else {
            sleepBlocker.release()
            nowPlaying.clear()
            return
        }
        if playerController.isPlaying, let episode = currentPlaybackEpisode {
            let title = currentPlaybackTitle ?? playerController.title
            sleepBlocker.hold(reason: "Anicat is playing \(title), episode \(episode)")
        } else {
            // Paused is idle as far as the viewer is concerned: a laptop
            // left on a paused frame should sleep like any other.
            sleepBlocker.release()
        }
        nowPlaying.updateProgress(
            elapsed: playerController.currentTime,
            duration: playerController.duration,
            rate: playerController.isPlaying ? playerController.playbackRate : 0
        )
    }

    /// "Stream Servers": every release the indexers found for this episode.
    public func loadReleaseCandidates(episode: Int) async -> [MediaDetailView.ReleaseCandidateItem] {
        guard let engine, let details = selectedMediaDetails else { return [] }
        do {
            let choices = try await engine.listReleaseCandidates(
                catalog: playbackCatalogForOpenDetail,
                catalogId: details.id,
                episode: Int64(episode),
                title: details.title
            )
            return choices.map {
                MediaDetailView.ReleaseCandidateItem(
                name: $0.name, seeders: Int($0.seeders), isDub: $0.isDub,
                seedersKnown: $0.seedersKnown, sizeBytes: $0.sizeBytes.map { Int64(clamping: $0) },
                isOther: $0.isOther
            )
            }
        } catch {
            return []
        }
    }

    /// Queues a "Download Episode". At most `DownloadScheduler` slots run at
    /// once (`pumpDownloads`); the rest show `.queued`.
    public func startDownload(episode: Int) {
        guard let details = selectedMediaDetails else { return }
        // `.failed` passes: that row's button reads "click to retry", and a
        // guard that admitted only nil and `.notStarted` made the retry a
        // silent no-op. The engine dedupes the same way.
        switch downloadStates[episode] {
        case .queued?, .downloading?, .done?: return
        case nil, .notStarted?, .failed?: break
        }
        let job = DownloadJob(
            catalog: playbackCatalogForOpenDetail, cardCatalog: currentDetailCatalog,
            catalogId: details.id, episode: episode, title: details.title, coverURL: details.coverURL
        )
        guard downloadScheduler.enqueue(job) else { return }
        UnfinishedDownload.remember(UnfinishedDownload(
            catalog: job.cardCatalog, catalogId: job.catalogId, episode: episode,
            title: job.title, coverURL: job.coverURL
        ))
        downloadStates[episode] = .queued
        setLibraryDownload(
            catalogId: job.catalogId, episode: episode, title: job.title,
            coverURL: job.coverURL, state: .queued, catalog: job.cardCatalog
        )
        pumpDownloads()
    }

    /// Queues the given (aired) episodes of the open page that are not
    /// downloaded, downloading or queued already.
    public func downloadAll(episodes: [Int]) {
        guard let details = selectedMediaDetails else { return }
        for episode in episodes
        where finishedDownload(catalog: currentDetailCatalog, catalogId: details.id, episode: episode) == nil {
            startDownload(episode: episode)
        }
    }

    private var isIdleForVPNRelease: Bool {
        currentPlaybackCatalogId == nil && activeStreamURL == nil && resolveStartedAt == nil
            && downloadScheduler.active.isEmpty && downloadScheduler.pending.isEmpty
    }

    /// Drops the VPN the play gate raised once no stream and no download
    /// needs it: `playbackStopped` pauses the swarms, but a queued download
    /// runs through the same engine and would otherwise go out unprotected.
    func releaseVPNIfIdle() {
        #if os(macOS)
        guard isIdleForVPNRelease else {
            AppLog.write("[vpn] release held: playing=\(currentPlaybackCatalogId != nil || activeStreamURL != nil) downloads=\(downloadScheduler.active.count + downloadScheduler.pending.count)")
            return
        }
        guard VPNGate.willRelease else { return VPNGate.releaseIfOurs() }
        // Halted first: a finished download goes on seeding, and a resolve
        // still in the engine would add its torrent after the disconnect.
        // On `pendingPlaybackStop` so the next play waits this out.
        let previous = pendingPlaybackStop
        pendingPlaybackStop = Task {
            await previous?.value
            guard isIdleForVPNRelease else { return }
            Self.torrentsMayRun = 0
            await engine?.haltTorrents()
            VPNGate.releaseIfOurs()
        }
        #endif
    }

    /// Fills the free slots. A job that ends in any state, `.failed`
    /// included, frees its slot, so one dead release never stalls the rest.
    func pumpDownloads() {
        while let job = downloadScheduler.next() {
            Task { @MainActor [weak self] in
                await self?.runDownload(job)
                self?.downloadScheduler.finish(job)
                self?.pumpDownloads()
                self?.releaseVPNIfIdle()
            }
        }
    }

    /// Runs one download and polls its progress into `downloadStates` until
    /// it finishes, one way or the other. The poll loop is the only client of
    /// `episodeDownloadStatus` — the row itself just reads
    /// `downloadStates[episode]`, same as every other piece of reactive state
    /// this model exposes.
    private func runDownload(_ job: DownloadJob) async {
        guard let engine else { return }
        let catalogId = job.catalogId
        let episode = job.episode
        let title = job.title
        let coverURL = job.coverURL
        let card = job.cardCatalog
        // Queued rows removed from the Downloads page were cancelled before
        // `next()`; the page can still have moved on since the enqueue.
        if selectedMediaDetails?.id == catalogId { downloadStates[episode] = .downloading(percent: 0) }
        setLibraryDownload(catalogId: catalogId, episode: episode, title: title, coverURL: coverURL, state: .downloading(percent: 0), catalog: card)
        let preferDub = UserDefaults.standard.string(forKey: "anicat_sub_dub") == "Dubbed"
        #if os(iOS)
        // Where the download starts, not where it is queued: the request has
        // to come from the app in the foreground, which a queued episode
        // minutes later may no longer be. The silent-audio keep-alive covers
        // the gap.
        let backgroundKey = DownloadBackgroundTasks.key(catalogId: catalogId, episode: episode)
        DownloadBackgroundTasks.shared.begin(key: backgroundKey, title: title, subtitle: "Episode \(episode)")
        #endif
        do {
            await pendingPlaybackStop?.value
            try await requireVPN()
            try await engine.startEpisodeDownload(
                // The page's catalog, not AniList's: a film downloaded
                // under `.anilist` searches for whatever anime carries the
                // same number.
                catalog: job.catalog,
                catalogId: catalogId,
                episode: Int64(episode),
                title: title,
                preferDub: preferDub,
                preferSmall: Self.prefersSmallerDownloads
            )
        } catch {
            if selectedMediaDetails?.id == catalogId { downloadStates[episode] = .failed(message: error.localizedDescription) }
            setLibraryDownload(catalogId: catalogId, episode: episode, title: title, coverURL: coverURL, state: .failed(message: error.localizedDescription), catalog: card)
            // Offline and VPN-less starts always fail: those are kept. Read
            // off the failure, not the tunnel, which may be back already.
            if NetworkReachability.shared.isOnline, !error.localizedDescription.contains("VPN") {
                UnfinishedDownload.forget(catalog: card, catalogId: catalogId, episode: episode)
            }
            #if os(iOS)
            DownloadBackgroundTasks.shared.finish(key: backgroundKey, success: false)
            #endif
            return
        }

        let catalog = job.catalog
        while true {
            // A cancelled task returns from `sleep` at once; with the error
            // swallowed this became a hot FFI poll until the download ended.
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch {
                #if os(iOS)
                DownloadBackgroundTasks.shared.finish(key: backgroundKey, success: false)
                #endif
                return
            }
            let status = await engine.episodeDownloadStatus(
                catalog: catalog,
                catalogId: catalogId,
                episode: Int64(episode)
            )
            let mirrorToDetailPage = selectedMediaDetails?.id == catalogId
            switch status {
            case .notStarted:
                if mirrorToDetailPage { downloadStates[episode] = .notStarted }
                setLibraryDownload(catalogId: catalogId, episode: episode, title: title, coverURL: coverURL, state: .notStarted, catalog: card)
            case .downloading(let percent):
                // Whole percents, and only written on change: Observation
                // invalidates on every set, and a tick that wrote the same
                // value still re-ran the episode list once a second.
                let next = MediaDetailView.EpisodeDownloadState.downloading(percent: percent.rounded())
                if mirrorToDetailPage, downloadStates[episode] != next { downloadStates[episode] = next }
                setLibraryDownload(catalogId: catalogId, episode: episode, title: title, coverURL: coverURL, state: .downloading(percent: percent), catalog: card)
                #if os(iOS)
                DownloadBackgroundTasks.shared.update(key: backgroundKey, percent: percent)
                #endif
                continue
            case .done(let path):
                if mirrorToDetailPage { downloadStates[episode] = .done(path: path) }
                setLibraryDownload(catalogId: catalogId, episode: episode, title: title, coverURL: coverURL, state: .done(path: path), catalog: card)
            case .failed(let message):
                AppLog.write("[downloads] \(title) episode \(episode) failed: \(message)")
                if mirrorToDetailPage { downloadStates[episode] = .failed(message: message) }
                setLibraryDownload(catalogId: catalogId, episode: episode, title: title, coverURL: coverURL, state: .failed(message: message), catalog: card)
            }
            var vpnStopped = false
            if case .failed(let message) = status { vpnStopped = message.contains("VPN") }
            if NetworkReachability.shared.isOnline, !vpnStopped {
                UnfinishedDownload.forget(catalog: card, catalogId: catalogId, episode: episode)
            }
            #if os(iOS)
            if case .done = status {
                DownloadBackgroundTasks.shared.finish(key: backgroundKey, success: true)
            } else {
                DownloadBackgroundTasks.shared.finish(key: backgroundKey, success: false)
            }
            syncDownloadKeepAlive()
            #endif
            return
        }
    }

    func setLibraryDownload(
        catalogId: Int64,
        episode: Int,
        title: String,
        coverURL: URL?,
        state: MediaDetailView.EpisodeDownloadState,
        catalog: MediaCard.CardCatalog = .anilist
    ) {
        if let idx = libraryDownloads.firstIndex(where: {
            $0.catalog == catalog && $0.catalogId == catalogId && $0.episode == episode
        }) {
            libraryDownloads[idx].state = state
        } else {
            libraryDownloads.append(
                LibraryDownload(
                    catalogId: catalogId,
                    episode: episode,
                    title: title,
                    coverURL: coverURL,
                    state: state,
                    catalog: catalog
                )
            )
        }
    }

    /// Handles real-time playback position changes from the player and records to SQLite.
    ///
    /// The SQLite progress write is a blocking call into the Rust core, and
    /// this used to make it, and a Discord presence write, synchronously on
    /// the main thread on every pause/resume and once a second. A single slow
    /// Discord write froze the whole player: mpv had already paused
    /// internally, but the redraw mpv's update callback queues onto the main
    /// thread (see `MpvSurface`'s render callback) couldn't run until the
    /// blocked call returned, so the screen and the play/pause button both
    /// sat frozen for however long that took. The progress write is
    /// dispatched off the main thread below; presence only hands state to the
    /// engine's worker, which owns the socket.
    public func handlePlaybackPositionChange(currentTime: Double, duration: Double) {
        guard let catalogId = currentPlaybackCatalogId,
              let episode = currentPlaybackEpisode,
              let engine else { return }

        if aniSkipAwaitingDuration, duration > 1, !playerController.awaitingNewFile {
            requestAniSkipTimes(catalogId: catalogId, episode: episode)
        }

        let rawStop = Int64(currentTime)
        let dur = Int64(duration)
        let stopTime = dur > 0 ? min(rawStop, dur) : rawStop
        guard stopTime >= 0 else { return }

        // Whether anything here is allowed to call this episode finished.
        // A stream that never really opened reports a sliver of a duration
        // and an instant end, and without this every rule below fires on it
        // at once -- marking the episode watched and auto-advancing into the
        // next one, which fails identically. A season went by in seconds.
        // Seconds mpv actually moved through, not seconds since the session
        // began: a stream stalled at its resume point for longer than the
        // minimum passed a wall-clock test (see `playedTo`).
        let completionRulesApply = duration >= Self.minimumCredibleDurationSeconds
            && playerController.secondsActuallyPlayed >= Self.minimumPlaybackBeforeCompletionSeconds

        let isPaused = !playerController.isPlaying
        let pauseEdgeChanged = isPaused != lastDiscordPaused
        if pauseEdgeChanged {
            lastDiscordPaused = isPaused
        }

        // Auto-advance AniList progress past the same 85% line that counts
        // an episode "watched" elsewhere, so bingeing through the built-in
        // player keeps the AniList list in sync the way ticking the episode
        // list's checkbox by hand already does — without this, only that
        // manual checkbox ever moved AniList's progress, while the local
        // watch-history registry (and so the resume offer) advanced on every
        // episode played. The two tracked different things and the resume
        // offer could point well past whatever AniList actually showed.
        if currentPlaybackCatalog == .anilist, !hasAdvancedAniListForCurrentEpisode,
           completionRulesApply {
            let percent = Double(stopTime) / Double(dur) * 100
            if percent >= Self.watchedThresholdPct {
                hasAdvancedAniListForCurrentEpisode = true
                AppLog.write("[progress] ep \(episode) watched at \(stopTime)s of \(dur)s (mpv played \(Int(playerController.secondsActuallyPlayed))s, reached \(Int(playerController.playedTo))s): advancing AniList")
                // The one moment in an episode where something is recorded
                // that the viewer cannot see happening. The flag above makes
                // it once per episode, not once per tick past the line.
                playFeedback(.watchedTick)
                // Reuses the episode list's own mark-watched path (status
                // transitions, COMPLETED-on-last-episode clamp) when the
                // detail page is open, and sends the same mutation itself
                // when it isn't — see `advanceAniListProgress`.
                Task { await self.advanceAniListProgress(catalogId: catalogId, episode: Int(episode)) }
                if !playerController.hasNextEpisode {
                    Task { await self.prepareNextSeasonOffer(catalogId: catalogId, episode: Int(episode)) }
                }
            }
        }

        #if os(tvOS)
        // The TV keeps its own film and series history on the local list:
        // there is no account behind TMDB titles, and with the status set
        // only by hand the Watching and Completed lists stayed empty however
        // much was watched. The Mac and phone still leave it to the viewer.
        if currentPlaybackCatalog != .anilist, !hasAdvancedAniListForCurrentEpisode,
           completionRulesApply, dur > 0,
           Double(stopTime) / Double(dur) * 100 >= Self.watchedThresholdPct {
            hasAdvancedAniListForCurrentEpisode = true
            let finished = currentPlaybackCatalog == .tmdbMovie || !playerController.hasNextEpisode
            let catalog = currentPlaybackCatalog
            engineIOQueue.async {
                let status = try? engine.cinemaListStatus(catalog: catalog, catalogId: catalogId)
                // A rewatch of something completed stays completed until its
                // last episode; anything else moves forward.
                let next = finished ? "COMPLETED" : (status == "COMPLETED" ? nil : "CURRENT")
                if let next, next != status {
                    try? engine.setCinemaListStatus(catalog: catalog, catalogId: catalogId, status: next)
                }
            }
        }
        #endif

        // Any catalog, not just AniList's: a downloaded film is as much space.
        if !hasQueuedWatchedDownloadRemoval, completionRulesApply, dur > 0,
           Double(stopTime) / Double(dur) * 100 >= Self.watchedThresholdPct {
            hasQueuedWatchedDownloadRemoval = true
            queueWatchedDownloadRemoval(catalogId: catalogId, episode: episode)
        }

        // Resolve the next episode into the second selected-file slot before
        // it is needed. Without this every auto-next was a cold resolve, a
        // black gap between episodes for as long as search plus pre-buffer
        // took. The result is not read here; the real play hits the reuse
        // path in `TorrentManager::resolve`. `preload: true` keeps it from
        // taking the playing-file pin off the episode mpv is reading.
        // Learn the opening from the next episode as soon as the stream is
        // running, rather than at the 75% preload: a show's first episode
        // spent its whole opening waiting for a comparison that only started
        // 20 minutes later.
        if currentPlaybackCatalog == .anilist, !hasBootstrappedOpening,
           !playerController.awaitingNewFile,
           Double(stopTime) >= Self.skipBootstrapAfterSeconds {
            // The flag is set inside, not here: the swarm may not be far
            // enough ahead yet, and then the next tick is a fresh chance.
            bootstrapOpeningDetection()
        }

        // The ending search runs off the playhead, not off that preload. It
        // used to hang from `nextEpisodePreloaded`, so the newest aired
        // episode of a weekly show — no next episode, no preload — kept its
        // ending even with the fingerprint already stored: measured on
        // Watari-kun 03, whose tail the stored reference finds at
        // 1328-1418s in 0.9s the moment anything asks it.
        if currentPlaybackCatalog == .anilist, !hasSearchedStoredEnding, completionRulesApply,
           !playerController.awaitingNewFile,
           Double(stopTime) / Double(dur) * 100 >= Self.nextEpisodePreloadPct {
            hasSearchedStoredEnding = true
            startStoredEndingDetection()
        }

        if currentPlaybackCatalog != .tmdbMovie, !hasPreloadedNextEpisode, completionRulesApply,
           playerController.hasNextEpisode,
           Double(stopTime) / Double(dur) * 100 >= Self.nextEpisodePreloadPct {
            hasPreloadedNextEpisode = true
            let sorted = playbackEpisodes
            if let index = sorted.firstIndex(where: { $0.number == Int(episode) }),
               sorted.indices.contains(index + 1),
               sorted[index + 1].isAired {
                let next = Int64(sorted[index + 1].number)
                let req = StreamRequest(
                    catalog: currentPlaybackCatalog,
                    catalogId: catalogId,
                    episode: next,
                    title: currentPlaybackTitle,
                    preferDub: UserDefaults.standard.string(forKey: "anicat_sub_dub") == "Dubbed",
                    chosenName: nil,
                    resumeFraction: nil,
                    preload: true
                )
                Task.detached(priority: .utility) {
                    guard await self.vpnAllowsBackgroundWork() else { return }
                    do {
                        let handle = try await engine.resolveStream(req: req)
                        await MainActor.run {
                            self.nextEpisodePreloaded(catalogId: catalogId, episode: next, url: handle.url)
                        }
                    } catch {
                        // A failed preload costs nothing visible: the real
                        // play resolves cold exactly as it did before.
                        print("[preload] episode \(next) not preloaded: \(error)")
                    }
                }
            }
        }

        // Auto-play-next: same near-end-of-duration check as the watched
        // threshold above, gated on the setting and on there being a next
        // episode at all. `playAdjacentEpisode` reuses the ordinary
        // next-episode path (episode list refresh, resume state, everything
        // `nextEpisode()`'s manual button already does) rather than
        // duplicating it here.
        // `isResolved` is anything but `.idle`: the card either advanced the
        // episode itself, or the viewer cancelled it. Both are decisions
        // already taken for this episode, and this check firing on top of
        // either would advance an episode the viewer had just said no to.
        // An idle countdown means no card ever came up (minimized player,
        // card turned off) and this behaves exactly as it always did.
        // "Stop after this episode" lands on the same near-the-end mark
        // auto-next uses, and is checked first: let auto-next go and the next
        // episode is already loading, so the timer never gets its moment.
        // Claiming `hasAutoAdvancedEpisode` is what stops it below. Not
        // gated on `autoPlayNextEnabled` -- the episode ends either way, and
        // this is about the machine going to sleep, not about advancing.
        if sleepTimer == .afterEpisode, !hasAutoAdvancedEpisode, completionRulesApply,
           Double(dur) - currentTime <= Self.autoAdvanceRemainingSeconds {
            hasAutoAdvancedEpisode = true
            sleepTimer = .off
            stopPlayback()
            return
        }

        if !hasLoggedAutoNextGates, duration > 0,
           duration - currentTime <= PlayerController.countdownTailSeconds {
            hasLoggedAutoNextGates = true
            let outro = playerController.outroStartTime.map { "\(Int($0))s" } ?? "none"
            print("[autonext] ep \(episode) at \(Int(currentTime))s of \(Int(duration))s: autoplay=\(playerController.autoPlayNextEnabled) hasNext=\(playerController.hasNextEpisode) episodes=\(playbackEpisodes.count) completionRules=\(completionRulesApply) countdown=\(playerController.nextEpisodeCountdown.phase) outroStart=\(outro) mini=\(playerController.isMiniPlayerActive)")
        }

        if !hasAutoAdvancedEpisode, !playerController.nextEpisodeCountdown.isResolved,
           completionRulesApply, Double(dur) - currentTime <= Self.autoAdvanceRemainingSeconds,
           playerController.autoPlayNextEnabled, playerController.hasNextEpisode {
            hasAutoAdvancedEpisode = true
            print("[autonext] end of ep \(episode) at \(Int(currentTime))s of \(Int(duration))s, playing next")
            startPlay { await self.playAdjacentEpisode(offset: 1) }
        }

        // Only record if whole second changed and valid
        let secondChanged = stopTime != lastRecordedSecond
        guard pauseEdgeChanged || secondChanged else { return }
        if secondChanged {
            lastRecordedSecond = stopTime
            // Pause edges reach the tile through `syncPlaybackSession`;
            // this is only the once-a-second elapsed time, three keys on a
            // dictionary already built.
            nowPlaying.updateProgress(
                elapsed: currentTime,
                duration: duration,
                rate: isPaused ? 0 : playerController.playbackRate
            )
        }

        let title = currentPlaybackTitle ?? (currentPlaybackCatalog == .anilist ? "Anime" : "Film")
        let catalog = currentPlaybackCatalog

        // Every tick, inline: the engine only swaps the wanted state under a
        // mutex and its worker decides whether Discord needs a write.
        publishPlaybackPresence()

        let playingURL = activeStreamURL
        engineIOQueue.async {
            if secondChanged {
                try? engine.recordProgress(
                    catalog: catalog,
                    catalogId: catalogId,
                    episodeNumber: episode,
                    stopTime: stopTime,
                    duration: dur
                )
                // The torrent's on-disk map for the seek bar, on this queue
                // because it is a synchronous FFI call like the two around
                // it. Empty for a downloaded file (nothing is pinned), in
                // which case mpv's own ranges are the whole bar.
                let onDisk = engine.playingFileBuffered().map {
                    BufferedSpan(start: $0.start, end: $0.end)
                }
                // Checked against what is playing when it lands: queued
                // behind a slow write, the outgoing file's map arrived after
                // the next episode (or the next release of this one) had
                // cleared it, and the bar showed the old file's pieces.
                DispatchQueue.main.async {
                    guard self.currentPlaybackCatalogId == catalogId,
                          self.currentPlaybackEpisode == episode,
                          self.activeStreamURL == playingURL,
                          self.playerController.torrentBufferedFractions != onDisk else { return }
                    self.playerController.torrentBufferedFractions = onDisk
                }
            }
        }

        if secondChanged {
            ContinuityManager.shared.advertisePlayback(
                catalogId: catalogId,
                catalog: Self.handoffCatalog(currentPlaybackCatalog),
                title: title,
                episode: Int(episode),
                timePositionSeconds: currentTime,
                durationSeconds: duration
            )
        }
    }

    /// Watch history is per device, and the only thing that crossed to the
    /// other one was the AniList episode number: an episode left at 12:34 on
    /// the Mac started from 0:00 on the phone. A Handoff the viewer picked up
    /// is the newest position there is, so it is written into this device's
    /// registry before the page opens and reads it back. AniList titles only;
    /// cinema keeps its own resume rows.
    func adoptHandoffPosition(catalogId: Int64, episode: Int, time: Double, duration: Double) async {
        guard let engine, time > 0, duration > 0 else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            engineIOQueue.async {
                try? engine.recordProgress(
                    catalog: .anilist,
                    catalogId: catalogId,
                    episodeNumber: Int64(episode),
                    stopTime: Int64(time),
                    duration: Int64(duration)
                )
                continuation.resume()
            }
        }
    }

    /// Persists an explicit track pick against the playing title. `nil`
    /// forgets it.
    ///
    /// On `engineIOQueue` like every other registry write: this is a
    /// synchronous SQLite call, and the queue's own comment records what one
    /// of those costs when it runs on the main actor mid-playback.
    func recordTrackMemory(_ memory: PlayerController.TrackMemory?) {
        guard let engine, let catalogId = currentPlaybackCatalogId else { return }
        let catalog = currentPlaybackCatalog
        engineIOQueue.async {
            try? engine.recordTitleTrackPreference(
                catalog: catalog,
                catalogId: catalogId,
                audioLang: memory?.audioLang,
                subtitleLang: memory?.subtitleLang,
                subtitleTitle: memory?.subtitleTitle
            )
        }
    }

    /// A synchronous registry or torrent read, run on `engineIOQueue` and
    /// awaited. Called on the main actor, such a read waited on the registry
    /// mutex behind whatever write the queue was running, and could read a
    /// position older than a write still queued there.
    func engineIO<T>(_ read: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            engineIOQueue.async { continuation.resume(returning: read()) }
        }
    }

    /// This title's remembered tracks, or `nil` when it has none.
    ///
    /// Awaited rather than fired off, and by the caller *before* the stream
    /// URL reaches mpv: `MpvSurface` applies the memory on
    /// `MPV_EVENT_FILE_LOADED`, and a read started alongside the load lands
    /// after that event as often as not, which would silently drop the
    /// remembered pick for that episode. Still on `engineIOQueue`, so the
    /// main actor waits on the continuation rather than on SQLite.
    /// `catalog` is not optional: `title_track_prefs` is keyed
    /// `(catalog, catalog_id)` like every other registry table, but the two
    /// FFI methods used to hardcode AniList — so picking a subtitle track on
    /// a film with TMDB id 550 wrote it against the anime with AniList id 550,
    /// and that anime's next episode opened with the film's choice.
    func loadTrackMemory(
        catalog: FfiCatalog,
        catalogId: Int64,
        engine: AnicatEngine
    ) async -> PlayerController.TrackMemory? {
        await withCheckedContinuation { continuation in
            engineIOQueue.async {
                let stored = (try? engine.titleTrackPreference(
                    catalog: catalog, catalogId: catalogId
                )) ?? nil
                continuation.resume(returning: stored.map {
                    PlayerController.TrackMemory(
                        audioLang: $0.audioLang,
                        subtitleLang: $0.subtitleLang,
                        subtitleTitle: $0.subtitleTitle
                    )
                })
            }
        }
    }

    /// Stops playback, records final progress into SQLite, and clears the Apple Handoff broadcast.
    /// mpv gave up on the playing file (see `PlayerController.onPlaybackFailed`).
    /// Closes the player and says so, with Retry re-resolving the same
    /// episode past the reuse cache: the stream that died is the one that
    /// cache would hand back.
    func handlePlaybackFailure(_ message: String) {
        let catalog = currentPlaybackCatalog
        let catalogId = currentPlaybackCatalogId
        let episode = currentPlaybackEpisode
        PlayerLog.write("[playback] failed: \(message)")
        // `handleEndOfFile` returned before moving `currentTime` to the
        // duration, so the resume point `stopPlayback` records is where the
        // stream died, not the end of an episode nobody saw.
        stopPlayback()
        // A local file (a download, the debug hook) has no episode to
        // search for again: the message alone.
        guard let catalogId, let episode else {
            errorMessage = message
            playFeedback(.error)
            return
        }
        errorMessage = message + " Retry searches for the episode again."
        errorRetryAction = { [weak self] in
            guard let self else { return }
            self.errorMessage = nil
            self.errorRetryAction = nil
            self.startPlay { [weak self] in
                _ = try? await self?.resolveAndPlay(catalog: catalog, catalogId: catalogId, episode: episode, forceNewFile: true)
            }
        }
        playFeedback(.error)
    }

    public func stopPlayback() {
        cancelOpeningWatchdog()
        stalledReleaseNames = []
        openingSwitchCount = 0
        openingFreshRetried = false
        // Inline and ahead of the queue: it returns at once, and a play
        // started right after this close must not have its presence wiped by
        // a clear that ran later.
        resetPausePresenceTimer()
        engine?.discordClearPresence(source: .playback)
        // `recordProgress` hits SQLite, which can stall. Closing the player is
        // the one action a viewer expects to be instant, so it stays off the
        // main actor.
        if let engine, let catalogId = currentPlaybackCatalogId, let episode = currentPlaybackEpisode {
            let dur = Int64(playerController.duration)
            let rawStop = Int64(playerController.currentTime)
            let stopTime = dur > 0 ? min(rawStop, dur) : rawStop
            let catalog = currentPlaybackCatalog
            engineIOQueue.async {
                try? engine.recordProgress(
                    catalog: catalog,
                    catalogId: catalogId,
                    episodeNumber: episode,
                    stopTime: stopTime,
                    duration: dur
                )
            }
        }
        // Release the playing-file pin and pause the session's torrents.
        // Without it a closed player kept downloading the rest of the
        // episode, and the preloaded next one, at full speed.
        if let engine {
            pendingPlaybackStop = Task.detached(priority: .utility) { await engine.playbackStopped() }
        }
        // mpv only stops in `dismantleNSView`, which SwiftUI runs after the
        // close fade has finished, so the episode kept talking for about a
        // second over the page it closed to. Mute, not pause: pause flips
        // the observed `pause` property and runs the play-state handlers
        // for a player that is already gone. The flag dies with the core,
        // and a new surface applies `isMuted` at setup.
        playerController.onSetMuted?(true)
        self.activeStreamURL = nil
        flushWatchedDownloadRemovals()
        self.isPlayerMinimized = false
        // Leaving the key set would keep the row it names tagged as a
        // `matchedGeometryEffect` source for the rest of the session, so the
        // *next* play — one started from somewhere with no row at all — would
        // fly its placeholder out of a stale episode still.
        self.openingPlayerSourceKey = nil
        self.openingPlayerThumbnailURL = nil
        self.currentPlaybackCatalogId = nil
        self.currentPlaybackEpisode = nil
        self.currentPlaybackTitle = nil
        resetPerEpisodeDedupState(discordPaused: nil)
        playerController.hasNextEpisode = false
        playerController.hasPreviousEpisode = false
        playerController.episodeList = []
        playerController.rememberedReleaseName = nil
        playerController.resolveStatus = nil
        playerController.resolveElapsedSeconds = nil
        playbackEpisodes = []
        playbackEpisodesCatalogId = nil
        playbackCoverURL = nil
        playbackMalId = nil
        ContinuityManager.shared.stopAdvertising()
        syncPlaybackSession()
        releaseVPNIfIdle()

        // Pinned to the main actor rather than inheriting the caller's
        // context: from the app this is always main, but a test calling
        // stopPlayback from a nonisolated context ran this on a cooperative
        // thread, and reading selectedMediaDetails there while the main
        // thread replaced it was a SIGBUS on a freed HeroBanner.Details.
        //
        // Tracked as the page's own task: untracked, `openDetail` could not
        // cancel it, and stopping then immediately opening another title
        // had the old title's fetch land on the new page.
        activeDetailTask?.cancel()
        let refresh = Task { @MainActor [engineIOQueue] in
            // Waits out the final `recordProgress` queued above. Read before
            // it landed, the engine's resume position was the previous tick's.
            await withCheckedContinuation { continuation in
                engineIOQueue.async { continuation.resume() }
            }
            await loadHistory()
            // Up Next is otherwise rebuilt only by a list edit or a full
            // refresh, and closing mid-episode is neither.
            if !watchingSummaries.isEmpty {
                rebuildUpNext()
                persistHomeCache()
            }
            guard let currentDetails = selectedMediaDetails else { return }
            // Refreshed through the catalog the page belongs to. `loadDetail`
            // is AniList's, and a cinema page's id is TMDB's: closing the
            // player over a film re-fetched that number *from AniList* and
            // replaced the page with whatever anime happened to carry it --
            // which is what "leaving a stream lands on a random title" was.
            if currentDetailCatalog == .anilist {
                // Forced: the page was usually opened or refreshed within
                // `detailFreshnessWindow` of pressing play, so the snapshot
                // was served and Resume kept the time from before this watch.
                await loadDetail(id: currentDetails.id, isManga: Self.isMangaFormat(currentDetails.format), forceRefresh: true)
            } else {
                await refreshCinemaDetailAfterPlayback(id: currentDetails.id)
            }
        }
        activeDetailTask = refresh
    }

    /// Races `resolveStream` against a plain timer so a stalled search or a
    /// dead swarm fails fast with a clear message instead of hanging with no
    /// ceiling at all. Returns just the stream URL string — `StreamHandle`
    /// itself isn't `Sendable` (a plain uniffi-generated struct), and the
    /// URL is the only field any caller reads.
    ///
    /// A gated continuation, not a task group: the resolve FFI call cannot
    /// be cancelled, and a group waits for every child, so neither the
    /// timeout nor Cancel returned before the engine did. Here the first of
    /// result, timeout and cancellation answers and the others are dropped.
    static func resolveWithTimeout(
        engine: AnicatEngine,
        req: StreamRequest,
        timeoutSeconds: Double
    ) async throws -> String {
        let race = ResolveRace()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.start(continuation, timer: Task {
                    guard (try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))) != nil else { return }
                    race.finish(.failure(NSError(
                        domain: "Anicat",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "No stream found after \(Int(timeoutSeconds))s. The search or download may be stalled — try again, or try a different episode."]
                    )))
                })
                // Cancelled before `start`: the handler found no
                // continuation to resume and this would wait out the resolve.
                if Task.isCancelled { return race.finish(.failure(CancellationError())) }
                Task {
                    do { race.finish(.success(try await engine.resolveStream(req: req).url)) } catch { race.finish(.failure(error)) }
                }
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    /// Resolves a torrent release and prepares the stream URL for playback.
    ///
    /// `fromStart` plays the episode from 0 regardless of what the registry
    /// has recorded for it — the detail page's "Start over" next to
    /// "Resume". Progress recording is untouched: the tick overwrites the
    /// stored position from wherever this play actually reaches.
    public func resolveAndPlay(
        catalog: FfiCatalog = .anilist,
        catalogId: Int64,
        episode: Int64,
        title: String? = nil,
        chosenName: String? = nil,
        fromStart: Bool = false,
        forceNewFile: Bool = false
    ) async throws -> URL {
        playGeneration &+= 1
        let generation = playGeneration
        if let stop = pendingPlaybackStop {
            await stop.value
            guard playGeneration == generation else { throw CancellationError() }
        }
        // Before any state is touched: a throw here leaves the previous
        // episode's chrome intact, and the engine has not been asked for a
        // swarm yet.
        #if os(macOS)
        try await requireVPN()
        guard playGeneration == generation else { throw CancellationError() }
        #endif
        // A reader open over the player is a reader over the picture. Both
        // sit above it by design -- opening a chapter while an episode plays
        // is a deliberate thing to do -- but a *stream* arriving under an
        // open reader is not: locally there is no way to ask for one from
        // inside the reader, and remotely there is, so a play sent from the
        // phone started behind whatever was being read and showed nothing at
        // all.
        closeReader()
        closeSyosetuReader()
        // A new file is coming; the last one's opening is no longer anyone's
        // concern. A fresh episode also starts with a clean slate of
        // releases the watchdog has given up on.
        cancelOpeningWatchdog()
        if currentPlaybackCatalogId != catalogId || currentPlaybackEpisode != episode {
            stalledReleaseNames = []
            openingSwitchCount = 0
            openingFreshRetried = false
        }

        let effectiveTitle = title ?? self.selectedMediaDetails?.title
            ?? self.registryTitle(catalog: catalog, id: catalogId)
            ?? (catalog == .anilist ? "Anime" : "Film")
        self.playerController.title = effectiveTitle
        self.playerController.episodeNumber = Int(episode)
        self.playerController.isLiveAction = catalog != .anilist
        self.playerController.isPlaying = true

        guard let engine else {
            throw NSError(domain: "Anicat", code: 1, userInfo: [NSLocalizedDescriptionKey: "Engine not initialized"])
        }

        isLoading = true
        defer { if playGeneration == generation { isLoading = false } }

        // From here on, anything mpv reports belongs to the outgoing file,
        // unless this is the same episode being asked for again: then no
        // new file will load, no FILE_LOADED will clear the gate, and the
        // numbers mpv is emitting are the right file's already. A named
        // release is the exception — same episode, different file — and
        // without that term the outgoing file's last ticks arrived against
        // the dedup flags this call had just reset, re-firing the AniList
        // advance and the N+1 preload, and auto-advancing outright when the
        // switch happened near the end of an episode.
        let replayingCurrent = activeStreamURL != nil
            && currentPlaybackCatalogId == catalogId
            && currentPlaybackEpisode == episode
            && chosenName == nil
            // A language switch is the second exception, for the same reason
            // a named release is: same episode, different file. Left out, the
            // gate stayed open and the outgoing file's ticks were handled as
            // the new one's.
            && !forceNewFile
        // What is playing right now, kept so a resolve that fails can put it
        // back. Everything below is written before the engine is asked for a
        // stream -- the resolve card needs a title and a number to show -- so
        // a failure used to leave the chrome describing an episode that never
        // loaded while the previous one carried on playing underneath it.
        // "It autoplays 10 again but under the name episode 11" was that.
        let previous = (
            catalog: self.currentPlaybackCatalog,
            catalogId: self.currentPlaybackCatalogId,
            episode: self.currentPlaybackEpisode,
            title: self.currentPlaybackTitle,
            playerTitle: self.playerController.title,
            episodeNumber: self.playerController.episodeNumber,
            episodeTitle: self.playerController.episodeTitle,
            releaseName: self.playerController.currentReleaseName,
            wasPlaying: self.activeStreamURL != nil
        )
        self.resolveChangesEpisode = previous.catalogId != catalogId || previous.episode != episode
        self.currentPlaybackCatalog = catalog
        self.currentPlaybackCatalogId = catalogId
        self.currentPlaybackEpisode = episode
        self.playerController.awaitingNewFile = !replayingCurrent
        // Only a release asked for by name is a release the player can tick
        // in its list; an ordinary play is whatever the engine's own race
        // landed on, which it does not report back.
        self.playerController.currentReleaseName = chosenName
        // Belongs to the episode whose list it was read with; the next
        // list read refills it.
        self.playerController.rememberedReleaseName = nil
        ensurePlaybackEpisodes(for: catalogId, engine: engine, catalog: catalog)
        self.currentPlaybackTitle = effectiveTitle
        // A fresh play always opens full-screen, not stuck minimized from
        // whatever the last session left it as.
        self.isPlayerMinimized = false
        resetPerEpisodeDedupState(discordPaused: false)
        // Cleared up front rather than left showing the previous episode's
        // skip window for however long the fetch below takes.
        self.playerController.setAniSkipTimes(nil)
        self.playerController.aniSkipStatus = nil
        self.playerController.clearDetectedSkips()
        skipDetectionTask?.cancel()
        skipDetectionTask = nil
        aniSkipAwaitingDuration = false
        // Same reasoning: a new episode's overlay shouldn't briefly letterbox
        // itself against the last episode's aspect ratio before mpv reports
        // the new one.
        self.playerController.videoDisplayWidth = nil
        self.playerController.videoDisplayHeight = nil
        self.playerController.decodedDisplayWidth = nil
        self.playerController.decodedDisplayHeight = nil
        // Whether this call still owns the player after an await: no newer
        // play started, and nothing (a downloaded file, a close) has put
        // another episode where this one wrote its own.
        func ownsPlay() -> Bool {
            playGeneration == generation && currentPlaybackCatalog == catalog
                && currentPlaybackCatalogId == catalogId && currentPlaybackEpisode == episode
        }

        // Restore any existing progress from SQLite or media metadata
        var initialDuration: Double = 0.0
        var initialTime: Double = 0.0
        // Only from the recorded (real) duration, never the AniList runtime
        // estimate below — that's a flat ~24min for every episode, and an
        // estimate-of-an-estimate byte offset would tell the Rust pre-buffer
        // gate to warm the wrong part of the file.
        var resumeFraction: Double?
        // Skipped wholesale for "Start over" rather than zeroed afterwards:
        // `resumeFraction` has to stay nil so the Rust pre-buffer gate warms
        // the head of the file, and `initialTime` has to stay 0 so
        // `MpvSurface` omits `--start` (it only passes one for
        // `currentTime > 0`). The recorded duration below is still worth
        // reading for the progress bar, so the fallback that fills it from
        // the AniList runtime keeps working either way.
        // Through `engineIOQueue`, so it reads after the close's final
        // `recordProgress` rather than racing it.
        let progress = fromStart ? nil : await engineIO {
            try? engine.getProgress(catalog: catalog, catalogId: catalogId, episodeNumber: episode)
        }
        guard ownsPlay() else { throw CancellationError() }
        if let progress {
            initialTime = Double(progress.stopTime)
            initialDuration = Double(progress.duration)
            // Resumes past the 85% mark too. Replaying from the start there
            // lost the place of anyone who left before the end: the owner,
            // "if i by accident leave the ep, it doesnt know where i am
            // anymore". Only a file played to its end starts over, since
            // resuming there ends it at once and auto-next takes over.
            if initialDuration > 0, initialDuration - initialTime < 10 {
                initialTime = 0
            }
            if initialTime > 0, initialDuration > 0 {
                resumeFraction = initialTime / initialDuration
            }
        }
        if initialDuration <= 0 {
            if let ep = playbackEpisodes.first(where: { $0.number == Int(episode) }),
               let runtime = ep.runtimeMinutes, runtime > 0 {
                initialDuration = Double(runtime * 60)
            }
        }
        self.playerController.currentTime = initialTime
        self.playerController.duration = initialDuration

        // Tells the torrent resolve's pre-buffer gate where mpv's `--start`
        // will actually land, so it warms that region of the swarm instead of
        // only proving byte 0 is healthy and handing off to a resume seek
        // that stalls forever on an unprioritized piece.
        // Settings' Sub/Dub picker was write-only until now — nothing read
        // `anicat_sub_dub` back, so choosing "Dubbed" changed nothing about
        // which release got picked.
        let preferDub = UserDefaults.standard.string(forKey: "anicat_sub_dub") == "Dubbed"
        let req = StreamRequest(
            catalog: catalog,
            catalogId: catalogId,
            episode: episode,
            title: effectiveTitle,
            preferDub: preferDub,
            chosenName: chosenName,
            resumeFraction: resumeFraction,
            preload: false
        )

        // Real feedback instead of a bare spinner: resolve is a single
        // opaque FFI call with no intermediate progress at all (unlike
        // `torrent/search.rs`'s own internal racing/grace-period logic,
        // which the timeout below mirrors), so the UI has nothing to show
        // except how long it's been waiting. And with no ceiling at all, a
        // stalled search or a dead swarm hung here indefinitely — three
        // minutes staring at a spinner with no way out, not a fast failure.
        let startedAt = Date()
        resolveStartedAt = startedAt
        // Only this resolve's own mark. A cancelled resolve's FFI call keeps
        // running and returns whenever the engine does; an unconditional
        // clear then took the card away from the play started after it.
        defer { if resolveStartedAt == startedAt { resolveStartedAt = nil } }
        // The engine publishes what each resolve is doing (`resolveProgress`,
        // a cheap synchronous read keyed by episode, so the N+1 preload and
        // the launch preresolve cannot speak for this play) and this turns it
        // into the line under the spinner, four times a second. Held on the
        // model so Cancel can stop it; see `cancelResolve`.
        activeResolvePoller?.cancel()
        let progressPoller = Task { @MainActor [weak self] in
            defer {
                // A newer resolve owns the line once it has started; clearing
                // it from here blanked that one's first reading.
                if let self, self.resolveStartedAt == nil || self.resolveStartedAt == startedAt {
                    self.playerController.resolveStatus = nil
                    self.playerController.resolveElapsedSeconds = nil
                }
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self, self.resolveStartedAt == startedAt else { return }
                let line = engine.resolveProgress(catalog: catalog, catalogId: catalogId, episode: episode)
                    .map { Self.resolveStatusLine($0) }
                // Written only on a change: the same value four times a second
                // is four invalidations of every view reading the controller,
                // the full player's body among them.
                if self.playerController.resolveStatus != line {
                    self.playerController.resolveStatus = line
                }
                let elapsed = Int(Date().timeIntervalSince(startedAt))
                let shown = elapsed > 2 ? elapsed : nil
                if self.playerController.resolveElapsedSeconds != shown {
                    self.playerController.resolveElapsedSeconds = shown
                }
            }
        }
        activeResolvePoller = progressPoller
        defer {
            progressPoller.cancel()
            if activeResolvePoller == progressPoller { activeResolvePoller = nil }
        }
        // 120s, not the original 45: `torrent/mod.rs`'s own `PREBUFFER_TIMEOUT`
        // is 40s *per candidate*, and a legitimate resolve can burn through
        // several tiers of fallback (the raced pair, the sequential rest of
        // the shortlist, then an extended pool of 6 more) before landing on
        // one that actually works — a real measured case in that file's own
        // comments describes 17 candidates, all four shortlisted ones dead,
        // before it succeeded further down the pool. 45s was cutting that
        // process off mid-fallback, not just catching genuinely stuck
        // resolves — likely exactly what happened resuming episode 9 here:
        // picking a specific release manually skips the fallback chain
        // entirely and went straight to a release that worked, instantly.
        let handleURL: String
        do {
            // The launch preresolve of this very episode may still be
            // searching; pressing Play on the first Up Next entry straight
            // after launch is the likeliest first click. A second resolve
            // beside it ran the indexer wave again and raced it for the same
            // swarm. Waiting hands this one the reuse path instead, and the
            // card shows the preresolve's own progress meanwhile, since that
            // is keyed to this episode.
            if chosenName == nil, catalog == .anilist, let inFlight = preresolveInFlight,
               inFlight.catalogId == catalogId, inFlight.episode == episode {
                await inFlight.task.value
                guard !Task.isCancelled, ownsPlay() else { throw CancellationError() }
            }
            handleURL = try await Self.resolveWithTimeout(engine: engine, req: req, timeoutSeconds: 120)
            // The Cancel button (`cancelResolve`) only cancels *waiting* on
            // this Task, not the FFI call itself mid-flight — check here so
            // a resolve that finishes after the viewer already gave up
            // doesn't start playback anyway.
            guard !Task.isCancelled, ownsPlay() else {
                throw CancellationError()
            }
        } catch {
            // Superseded: putting this call's "previous" back would
            // overwrite the play, file or close that replaced it.
            guard ownsPlay() else { throw CancellationError() }
            // No new file is coming; whatever is still playing owns the
            // position again.
            self.playerController.awaitingNewFile = false
            let airedRecently = episodeAiredRecently(catalogId: catalogId, episode: episode)
            restorePlaybackIdentity(previous)
            // A cancel is the viewer's own doing and every caller matches
            // it by type; wrapping it would turn Cancel into an error toast.
            if error is CancellationError { throw error }
            throw PlaybackFailure(error, catalog: catalog, episode: episode, airedRecently: airedRecently)
        }
        guard let streamURL = URL(string: handleURL) else {
            self.playerController.awaitingNewFile = false
            restorePlaybackIdentity(previous)
            throw PlaybackFailure(
                NSError(domain: "Anicat", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid stream URL: \(handleURL)"]),
                catalog: catalog,
                episode: episode
            )
        }

        // Re-read after every resolve rather than left nil for the release
        // menu to refill: that menu caches its list per title and episode,
        // and a release switch changes neither, so after a switch no row
        // carried the tag for the rest of the episode.
        let remembered = await engineIO {
            engine.rememberedReleaseName(catalog: catalog, catalogId: catalogId, episode: episode, preferDub: preferDub)
        }
        // Read here, above the assignment that hands mpv the URL — see
        // `loadTrackMemory` for why the ordering is the whole point.
        let trackMemory = await loadTrackMemory(catalog: catalog, catalogId: catalogId, engine: engine)
        guard ownsPlay() else { throw CancellationError() }
        self.playerController.rememberedReleaseName = remembered
        self.playerController.titleTrackMemory = trackMemory

        // Before returning streamURL, configure playerController with actual title, episode number, and duration
        self.playerController.title = effectiveTitle
        self.playerController.episodeNumber = Int(episode)
        self.playerController.episodeTitle = playbackEpisodes.first(where: { $0.number == Int(episode) })?.title ?? ""
        self.playerController.isPlaying = true
        if self.playerController.duration <= 0 && initialDuration > 0 {
            self.playerController.duration = initialDuration
        }

        // One explicit curve here, the same length as the detail page's own
        // open/close (`closeDetail`, `loadDetail`), rather than a bare
        // `.animation(value:)` modifier at the view side — relying on that
        // alone left the player's entrance timed by whatever SwiftUI's
        // default "smooth" spring happens to be, uncoordinated with
        // everything else that's mounting at the same instant (the chrome
        // bars' own appear animation, the mini-player fading out if it was
        // showing), which is what read as jittery rather than one clean
        // transition.
        withAnimation(.smooth(duration: 0.42)) {
            self.activeStreamURL = streamURL
        }
        playFeedback(.playerOpen)
        // The pre-buffer gate proved the swarm was delivering when the URL
        // was minted; nothing above watches whether it still is once mpv
        // starts reading. See `startOpeningWatchdog`.
        if !replayingCurrent {
            startOpeningWatchdog(catalog: catalog, catalogId: catalogId, episode: episode)
        }
        // Replaying the episode already loaded produces the same stream URL,
        // so `MpvSurface` sees no change and never reopens the file — the
        // `--start` argument that normally carries `fromStart` is only read
        // when a file is opened. Without an explicit seek, "Start over" on
        // the loaded episode set `currentTime` to 0 and the next position
        // tick put it straight back.
        if fromStart, replayingCurrent {
            self.playerController.seek(to: 0)
        }
        // Publishes the Now Playing tile as a side effect, here and not on
        // the first position tick: media keys route to the app only once
        // the tile is up with `playbackState == .playing`, and mpv has not
        // yet been handed the URL, so this is before the first frame.
        updateEpisodeNavigationState()
        syncPlaybackSession()

        // AniSkip is keyed by MAL id, so only anime (not the other catalogs
        // `resolveAndPlay` might grow) and only titles AniList actually has a
        // MAL mapping for. Fire-and-forget: skip times are a nicety, not
        // worth delaying the return of `streamURL` over.
        requestAniSkipTimes(catalogId: catalogId, episode: episode)

        // Apple Handoff: broadcast current playback activity to iPhone / iPad / Mac
        ContinuityManager.shared.advertisePlayback(
            catalogId: catalogId,
            catalog: Self.handoffCatalog(catalog),
            title: effectiveTitle,
            episode: Int(episode),
            timePositionSeconds: playerController.currentTime
        )

        publishPlaybackPresence()

        return streamURL
    }

    /// The engine's resolve progress as the line under the spinner.
    nonisolated static func resolveStatusLine(_ progress: ResolveProgress) -> String {
        switch progress.phase {
        case .remembered:
            return "Checking last release"
        case .searching:
            return progress.candidates > 0
                ? "Found \(progress.candidates) release\(progress.candidates == 1 ? "" : "s")"
                : "Searching indexers"
        case .connecting:
            guard let release = progress.release, !release.isEmpty else { return "Connecting" }
            return "Connecting to \(abbreviateReleaseName(release))"
        case .buffering:
            let rate = progress.bytesPerSecond
            if rate == 0 { return "Waiting for peers" }
            if rate >= 1_048_576 {
                return String(format: "Buffering at %.1f MB/s", Double(rate) / 1_048_576)
            }
            return "Buffering at \(rate / 1024) KB/s"
        }
    }

    /// Release names run to 80-odd characters and the discriminating part
    /// (group at the front, resolution and codec at the back) sits at both
    /// ends, so the middle is what goes.
    nonisolated static func abbreviateReleaseName(_ name: String, limit: Int = 40) -> String {
        guard name.count > limit else { return name }
        let head = name.prefix(limit - 16)
        let tail = name.suffix(15)
        return "\(head)…\(tail)"
    }
}

/// What a failed play says to the viewer.
///
/// The engine's errors are written for the person reading stderr ("All
/// torrent candidates failed (last error: swarm too slow: 532 KB/s, needs
/// 568 KB/s to plausibly keep up)"), and shown as-is they told a viewer
/// what broke but never what to do about it. `localizedDescription` is the
/// sentence to show, with one implied action; the engine's own text is kept
/// on `rawEngineText` and printed once, so nothing leaves the log.
public struct PlaybackFailure: LocalizedError, CustomDebugStringConvertible {
    public enum Kind: Equatable, Sendable {
        case nothingFound
        case swarmTooSlow
        case aniListDown
        case other
    }

    public let kind: Kind
    public let catalog: FfiCatalog
    public let episode: Int64
    public let rawEngineText: String
    /// Whether the episode aired in the last few days; nil when its air date
    /// is not known. Only then is "not out yet" the likely reason.
    public let airedRecently: Bool?

    public init(_ error: Error, catalog: FfiCatalog, episode: Int64, airedRecently: Bool? = nil) {
        let raw = Self.engineText(of: error)
        self.rawEngineText = raw
        self.catalog = catalog
        self.episode = episode
        self.airedRecently = airedRecently
        self.kind = Self.classify(raw)
        print("[play] \(catalog) episode \(episode) failed: \(raw)")
    }

    /// A film is played as its catalog's episode 1, so the anime wording
    /// told a viewer who pressed Play on Dune "Nothing found for episode 1
    /// yet. Releases usually appear within a day of airing."
    private var subject: String {
        catalog == .tmdbMovie ? "this film" : "episode \(episode)"
    }

    public var errorDescription: String? {
        switch kind {
        case .nothingFound:
            if catalog == .tmdbMovie {
                return "No release of this film was found. Recent films can take a while to appear."
            }
            // "Yet" told a viewer of a 2009 show to wait for a release
            // that was never coming.
            switch airedRecently {
            case true?:
                return "Nothing found for episode \(episode) yet. Releases usually appear within a day of airing."
            case false?:
                return "Nobody is sharing episode \(episode) right now. Older shows often have few people sharing them; try again later."
            case nil:
                return "No release of episode \(episode) was found."
            }
        case .swarmTooSlow:
            return "Every release is too slow right now. Try again in a minute, or pick a release from the player menu."
        case .aniListDown:
            return "AniList is having an outage. Playback still works from the episode list once it is back."
        case .other:
            return "Could not start \(subject). \(rawEngineText)"
        }
    }

    public var debugDescription: String {
        "PlaybackFailure(\(kind), \(catalog) episode \(episode)): \(rawEngineText)"
    }

    /// The message the engine wrote, without the `AnicatError.NotFound(msg:
    /// ...)` wrapper `String(reflecting:)` puts around it -- that wrapper
    /// is what the generated `localizedDescription` returns, and it was
    /// the first thing on screen in every error toast.
    static func engineText(of error: Error) -> String {
        if let engineError = error as? AnicatError {
            switch engineError {
            case let .Network(msg), let .NotFound(msg), let .Storage(msg), let .Internal(msg):
                return msg
            }
        }
        return error.localizedDescription
    }

    static func classify(_ raw: String) -> Kind {
        let text = raw.lowercased()
        if text.contains("anilist_down:") { return .aniListDown }
        if text.hasPrefix("no torrent found") || text.hasPrefix("no hd torrent found")
            || text.hasPrefix("no title to search") {
            return .nothingFound
        }
        // "All torrent candidates failed (last error: ...)" wraps whichever
        // per-candidate reason came last; every one of them is a swarm that
        // did not deliver, so the wrapper alone is enough to classify.
        if text.contains("all torrent candidates failed") || text.contains("no seeders")
            || text.contains("swarm too slow") || text.contains("pre-buffer timed out") {
            return .swarmTooSlow
        }
        return .other
    }
}

extension AppModel {
    /// Test hook: plays a local file straight into the player, no resolve.
    /// Only reachable through the ANICAT_DEBUG_PLAY_FILE environment
    /// variable, read once at launch; it exists so a driven test copy can
    /// exercise the player without a torrent and without taking focus.
    public func debugPlayLocalFile(_ path: String) {
        playerController.title = (path as NSString).lastPathComponent
        playerController.episodeNumber = 1
        playerController.awaitingNewFile = true
        playerController.isPlaying = true
        activeStreamURL = URL(fileURLWithPath: path)
        // The real play path syncs from `resolveAndPlay`; without this the
        // debug file skipped the audio session and the orientation lock, so
        // the simulator check of either would have passed on nothing.
        syncPlaybackSession()
    }
}

extension AppModel {
    /// Whether `episode` of `catalogId` aired within the last three days, from
    /// whichever episode list holds that title. Nil without an air date.
    func episodeAiredRecently(catalogId: Int64, episode: Int64) -> Bool? {
        let list = playbackEpisodesCatalogId == catalogId ? playbackEpisodes
            : (selectedMediaDetails?.id == catalogId ? selectedEpisodes : [])
        guard let raw = list.first(where: { $0.number == Int(episode) })?.airDate,
              let aired = try? Date(raw, strategy: Date.ISO8601FormatStyle().year().month().day())
        else { return nil }
        return Date().timeIntervalSince(aired) < 3 * 24 * 3600
    }

    /// The playing torrent as stream details rows; empty for a file with no
    /// swarm behind it (a download).
    nonisolated static func torrentDetailRows(_ stats: PlayingTorrentStats?) -> [StreamDetailRow] {
        guard let stats else { return [] }
        func mb(_ bytes: UInt64) -> String { String(format: "%.0f MB", Double(bytes) / 1_048_576) }
        var rows: [StreamDetailRow] = []
        if let name = stats.torrentName { rows.append(StreamDetailRow("Torrent", name)) }
        if let file = stats.fileName { rows.append(StreamDetailRow("File", file)) }
        let percent = stats.fileBytes > 0 ? Double(stats.fileDownloadedBytes) / Double(stats.fileBytes) * 100 : 0
        rows.append(StreamDetailRow("On disk", "\(mb(stats.fileDownloadedBytes)) of \(mb(stats.fileBytes)) (\(String(format: "%.1f", percent))%)"))
        rows.append(StreamDetailRow("Swarm", stats.finished
            ? "complete, \(stats.state)"
            : String(format: "%@, %.2f MiB/s down, %.2f MiB/s up", stats.state, stats.downloadMibPerSec, stats.uploadMibPerSec)))
        rows.append(StreamDetailRow("Peers", "\(stats.peersLive) live, \(stats.peersConnecting) connecting, \(stats.peersSeen) seen"))
        return rows
    }

    /// The playing swarm in the few words that fit under a spinner. Nil for
    /// no swarm and for a finished file: a stall on a complete file is mpv's,
    /// and a peer count there would point at the wrong culprit.
    nonisolated static func swarmSummary(_ stats: PlayingTorrentStats?) -> String? {
        guard let stats, !stats.finished else { return nil }
        guard stats.peersLive > 0 else {
            return stats.peersConnecting > 0 ? "Connecting to \(stats.peersConnecting) peers" : "No peers"
        }
        let peers = "\(stats.peersLive) peer\(stats.peersLive == 1 ? "" : "s")"
        let rate = stats.downloadMibPerSec >= 1
            ? String(format: "%.1f MB/s", stats.downloadMibPerSec)
            : "\(Int(stats.downloadMibPerSec * 1024)) KB/s"
        return "\(peers) \u{00B7} \(rate)"
    }
}

/// The one answer `AppModel.resolveWithTimeout` gives. Finished from the main
/// actor and from a cancellation handler on any thread, hence the lock.
private final class ResolveRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var timer: Task<Void, Never>?

    func start(_ continuation: CheckedContinuation<String, Error>, timer: Task<Void, Never>) {
        lock.withLock {
            self.continuation = continuation
            self.timer = timer
        }
    }

    func finish(_ result: Result<String, Error>) {
        let (continuation, timer) = lock.withLock {
            defer { self.continuation = nil; self.timer = nil }
            return (self.continuation, self.timer)
        }
        timer?.cancel()
        continuation?.resume(with: result)
    }
}
