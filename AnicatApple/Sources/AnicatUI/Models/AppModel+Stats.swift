// AppModel, on-demand screens: the Stats page's registry snapshot and the
// schedule calendar's per-month airing windows. Neither is part of
// `refreshAll` — both are paid for when their screen is opened, and the
// calendar's month cache is what keeps paging back and forth free.

import Foundation
import AnicatCoreKit

extension AppModel {
    /// `"YYYY-MM"` for the month `date` falls in. Built by hand rather than
    /// through a `DateFormatter` so it cannot pick up a non-Gregorian
    /// calendar or a localized numbering system and stop matching itself
    /// across a locale change.
    nonisolated static func calendarMonthKey(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }

    /// Fills `calendarMonths` for the month `month` falls in, once.
    ///
    /// The window runs a week past each end of the month because the grid's
    /// first and last rows are padded with the neighbouring months' days, and
    /// those cells are drawn with their slots like any other. Without the
    /// overhang they came up empty and the last week of a month looked like
    /// nothing was airing.
    public func loadCalendarMonth(_ month: Date) async {
        guard let engine else { return }
        let calendar = Calendar.current
        let key = Self.calendarMonthKey(month, calendar: calendar)
        guard calendarMonths[key] == nil, !calendarLoadingMonths.contains(key) else { return }

        guard let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: month)),
              let monthEnd = calendar.date(byAdding: .month, value: 1, to: monthStart),
              let from = calendar.date(byAdding: .day, value: -7, to: monthStart),
              let to = calendar.date(byAdding: .day, value: 7, to: monthEnd) else { return }

        calendarLoadingMonths.insert(key)
        defer { calendarLoadingMonths.remove(key) }
        do {
            let slots = try await engine.airingSchedule(
                fromUnix: Int64(from.timeIntervalSince1970),
                toUnix: Int64(to.timeIntervalSince1970)
            )
            recordAniListSuccess()
            calendarMonths[key] = ScreenshotFixtures.isEnabled ? ScreenshotFixtures.calendar(slots) : slots
        } catch {
            // Deliberately leaves the key unset: caching the empty result
            // would make one failed request mean the month stays blank for
            // the rest of the session, with no way to ask again.
            recordAniListFailure(error)
        }
    }

    /// The Stats page's snapshot. Synchronous — `watchStats` reads the local
    /// registry and never touches the network — so there is no loading state
    /// to carry and nothing to cancel.
    ///
    /// Called when the Stats section opens, and only there. The obvious other
    /// trigger, "after progress is recorded", would have to hook
    /// `recordProgress` inside the playback path; the numbers are a day's
    /// resolution in every panel but the streak, so reloading on open is what
    /// the page actually needs.
    public func loadWatchStats() {
        guard let engine else { return }
        if ScreenshotFixtures.isEnabled {
            // The registry is the owner's real watch log, shared with the
            // test bundle; the Stats page is fixture data like the shelves.
            let ids = watchingItems.map(\.id)
            watchStatsSnapshot = ScreenshotFixtures.watchStats(days: 365, topTitleIDs: ids)
            watchStatsRecentSnapshot = ScreenshotFixtures.watchStats(days: 30, topTitleIDs: Array(ids.dropFirst(2)) + Array(ids.prefix(2)))
            return
        }
        // Cinema mode asks about films and series alone. A Stats page
        // answering about anime while the app is showing films is not a
        // mixed view, it is a wrong one -- the registry holds both.
        let catalogs: [FfiCatalog] = appMode == .cinema ? [.tmdbMovie, .tmdbTv] : [.anilist]
        // Off the main actor: two registry aggregations as synchronous FFI
        // calls on it after every player close. Off it, an anime read still
        // running when the mode switches to cinema would land last and put
        // anime numbers on the Films page; only the newest read publishes.
        Self.statsGeneration += 1
        let generation = Self.statsGeneration
        Task {
            let (year, recent) = await Task.detached(priority: .userInitiated) {
                (try? engine.watchStats(days: 365, catalogs: catalogs),
                 try? engine.watchStats(days: 30, catalogs: catalogs))
            }.value
            guard generation == Self.statsGeneration else { return }
            watchStatsSnapshot = year
            watchStatsRecentSnapshot = recent
        }
    }

    /// See `loadWatchStats`. Static: an extension cannot add a stored
    /// property to `AppModel`, and the app has one model.
    private static var statsGeneration = 0

    /// Fetches the title and cover of a registry row no shelf has loaded, so
    /// the Stats page can name it instead of printing "AniList #177552".
    /// One lookup per id per session; the detail call is cached by core.
    /// Chapters read, for the History log. Local like the watch log, and
    /// like it needing no token: the registry recorded it.
    @MainActor
    public func loadReadingActivity() {
        guard let engine, !ScreenshotFixtures.isEnabled else { return }
        let rows = (try? engine.readingActivity(limit: 120)) ?? []
        readingActivity = rows.map {
            HistoryView.ReadingEntry(
                catalogId: $0.catalogId,
                chapterId: $0.chapterId,
                chapterNumber: $0.chapterNumber,
                readAt: $0.readAt
            )
        }
        // The log names titles out of `knownTitles`, which is filled from
        // whatever shelves have loaded -- a manga read months ago may be on
        // none of them.
        // Manga first: these are reading rows, and asked for as ANIME, which
        // this used to do, a manga id is "no such media" and was never named.
        resolveMissingTitles(readingActivity.map(\.catalogId), preferManga: true)
    }

    /// One id from the stats panels, which show anime and manga alike. The
    /// same path as History's, so it gets the other type on a NotFound, the
    /// session's negative set, and a pending entry that is cleared when the
    /// lookup ends; this one used to leave a failed id pending for good.
    @MainActor
    public func ensureKnownTitle(_ id: Int64) {
        resolveMissingTitles([id])
    }
}
