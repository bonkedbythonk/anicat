import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A zero-sized view whose only job is to watch three model properties and
/// drive the system integrations off them.
///
/// It exists as a view rather than as `didSet` on the properties themselves
/// because the properties it needs — `upNextItems`, `libraryDownloads`,
/// `currentNavSection` — belong to the parts of `AppModel` the rest of the
/// app writes, and a `didSet` there would put notification work inside the
/// loading path. It is a separate view rather than modifiers
/// on `RootView` so that recomputing the signatures re-evaluates this body
/// and not the whole window's.
public struct SystemIntegrationObserver: View {
    private let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    private let reachability = NetworkReachability.shared
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    public var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            // Mounted in both platform branches of `AnicatApp`, which makes
            // it the one place a reconnect hook reaches macOS and iOS alike.
            #if os(iOS)
            // The cache cap is sized for playback — an episode plus its N+1
            // preload is most of 3 GiB — which is the right budget while
            // watching and the wrong one for a phone that has stopped. The
            // playing torrent is exempt inside the engine, so backgrounding
            // mid-episode with audio still running keeps what it is reading.
            .onChange(of: scenePhase) { _, phase in
                // Background only, not inactive: a pulled-down Control
                // Centre is inactive, and the app is not suspended there.
                AppModel.isInBackground = phase == .background
                model.syncDownloadKeepAlive()
                // The remote's socket does not survive suspension, and the
                // cancellation is not delivered until the app is resumed --
                // so it is hung up on the way out and redialled on the way
                // back in. Without this the first thing a returning viewer
                // met was a remote that looked connected and answered
                // nothing, then a "Disconnected" screen with a retry button
                // they had to press on every single launch.
                if phase == .active, let node = BonjourDiscovery.shared.discoveredMacNode {
                    RemoteClient.shared.ensureConnected(to: node)
                }
                if phase == .active {
                    model.refreshListsOnForeground()
                    model.warmEngineAfterResume()
                }
                guard phase == .background else { return }
                RemoteClient.shared.disconnect()
                // Not while a download is in flight: the purge evicts every
                // torrent but the one playing, and a download is neither.
                // Seen: Home pressed at 59 MB into an episode, the engine
                // logged "evicted ... 06 [1080p].mkv", the row went to
                // failed. The download simply waits out the suspension.
                let downloading = model.libraryDownloads.contains { row in
                    if case .downloading = row.state { return true }
                    return false
                }
                if !downloading {
                    Task { await model.purgeStreamCacheForBackground() }
                }
            }
            // A Mac that appears *while* the app is in the foreground -- it
            // was launched, or woke, after this phone did.
            .onChange(of: BonjourDiscovery.shared.discoveredMacNode?.id) { _, _ in
                guard scenePhase == .active,
                      let node = BonjourDiscovery.shared.discoveredMacNode else { return }
                RemoteClient.shared.ensureConnected(to: node)
            }
            // A Mac coming into range is the whole trigger. `syncQuietly`
            // does nothing unless that Mac has approved this phone before,
            // so this cannot raise an approval alert on a Mac nobody asked
            // to pair with.
            .onChange(of: BonjourDiscovery.shared.discoveredMacNode?.id) { _, _ in
                guard let node = BonjourDiscovery.shared.discoveredMacNode else { return }
                RemoteClient.shared.syncQuietly(with: node)
            }
            #endif
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                model.refreshListsOnForeground()
            }
            #endif
            .task {
                reachability.start {
                    // Quietly: this fires while the viewer is looking at
                    // whatever the failed load left behind, and a loading
                    // spinner over it would be the second interruption.
                    Task { await model.refreshAll(showLoading: false) }
                    Task { await model.resumeUnfinishedDownloads() }
                }
            }
            .onChange(of: model.systemIntegrationSignature, initial: true) { _, _ in
                model.refreshSystemIntegrations()
            }
            .onChange(of: model.currentNavSection) { _, _ in
                model.updateDockBadge()
            }
    }
}
