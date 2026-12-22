import Foundation
import Testing
@testable import AnicatUI

/// Jobs are `title * 10 + episode`, so `job / 10` is the title.
@Suite struct DownloadSchedulerTests {
    private func scheduler(limit: Int = 2) -> DownloadScheduler<Int, Int> {
        DownloadScheduler(limit: limit) { $0 / 10 }
    }

    @Test func startsAtMostTwoTitlesAndKeepsTheRestWaiting() {
        var scheduler = scheduler()
        for job in [11, 21, 31] { let queued = scheduler.enqueue(job); #expect(queued) }
        let first = scheduler.next(), second = scheduler.next(), third = scheduler.next()
        #expect([first, second, third] == [11, 21, nil])
        #expect(scheduler.pending == [31])
    }

    @Test func oneTitleRunsOneEpisodeAtATime() {
        var scheduler = scheduler()
        for job in [11, 12, 13, 21] { _ = scheduler.enqueue(job) }
        let first = scheduler.next(), second = scheduler.next(), blocked = scheduler.next()
        // 12 and 13 wait behind 11; title 2 takes the other slot.
        #expect([first, second, blocked] == [11, 21, nil])
        scheduler.finish(11)
        let next = scheduler.next()
        #expect(next == 12)
    }

    @Test func aFailedJobFreesItsSlotForTheNext() {
        var scheduler = scheduler()
        for job in [11, 12, 21, 31] { _ = scheduler.enqueue(job) }
        _ = scheduler.next(); _ = scheduler.next()
        scheduler.finish(11)
        let third = scheduler.next()
        #expect(third == 12)
        scheduler.finish(21)
        let fourth = scheduler.next()
        #expect(fourth == 31)
    }

    @Test func refusesDuplicatesAndDropsCancelledJobs() {
        var scheduler = scheduler(limit: 1)
        let added = scheduler.enqueue(11), again = scheduler.enqueue(11)
        #expect(added && !again)
        _ = scheduler.next()
        let whileRunning = scheduler.enqueue(11)
        #expect(!whileRunning)
        _ = scheduler.enqueue(21)
        scheduler.cancelPending { $0 == 21 }
        scheduler.finish(11)
        let none = scheduler.next()
        #expect(none == nil)
    }
}

@Test func unfinishedDownloadsSurviveUntilTheyEnd() throws {
    let defaults = try #require(UserDefaults(suiteName: "anicat-unfinished-test"))
    defaults.removePersistentDomain(forName: "anicat-unfinished-test")
    let row = UnfinishedDownload(catalog: .anilist, catalogId: 1, episode: 3, title: "A", coverURL: nil)

    UnfinishedDownload.remember(row, in: defaults)
    UnfinishedDownload.remember(row, in: defaults)
    #expect(UnfinishedDownload.load(from: defaults) == [row])

    // Same number in another catalog is another title.
    UnfinishedDownload.forget(catalog: .tmdbTv, catalogId: 1, episode: 3, in: defaults)
    #expect(UnfinishedDownload.load(from: defaults) == [row])
    UnfinishedDownload.forget(catalog: .anilist, catalogId: 1, episode: 3, in: defaults)
    #expect(UnfinishedDownload.load(from: defaults).isEmpty)
}

#if os(macOS)
@Test func torrentsRunOnlyInsideTheTunnelWhenOneIsRequired() {
    #expect(VPNGate.isSafe(required: false, state: "Disconnected"))
    #expect(VPNGate.isSafe(required: true, state: "Connected"))
    for state in ["Disconnected", "Connecting", "Reconnecting", "Interrupted", nil] {
        #expect(!VPNGate.isSafe(required: true, state: state))
    }
}
#endif
