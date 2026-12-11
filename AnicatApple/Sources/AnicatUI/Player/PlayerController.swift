import Foundation
import SwiftUI
import Observation
import CoreGraphics
import VideoToolbox
import Libavfilter
#if os(macOS)
import AppKit

/// The real Anicat content window, set once by `WindowConfigurator` in the
/// app target the moment SwiftUI hands it a window. `NSApp.keyWindow` is
/// racy during any transition where something else (mpv's render view, a
/// sheet, a popover) could briefly hold key status — this is the one
/// reference that's unambiguously "our window" for anything driving it from
/// AnicatUI, like the player's auto-fullscreen.
@MainActor
public enum AppWindow {
    public static weak var main: NSWindow?
    public static var isPlaybackActive: Bool = false

    public static func setToolbarVisible(_ visible: Bool) {
        main?.toolbar = nil
    }

    /// Hides or shows the close, minimize and zoom buttons. Hidden while a
    /// stream is up: see the player mount in `RootView`.
    public static func setTrafficLightsHidden(_ hidden: Bool) {
        trafficLightsHidden = hidden
        watchFullScreenForChrome()
        applyChrome()
    }

    private static var trafficLightsHidden = false
    private static var chromeObserver: NSObjectProtocol?

    /// The hide is re-applied after every fullscreen transition. Playback
    /// hides the lights on the `activeStreamURL` edge and the fullscreen
    /// enter happens *after* it (from `PlayerView.onFirstFrame`), and AppKit
    /// rebuilds the titlebar for the fullscreen strip: the hide landed on
    /// views that were then replaced, so the lights came back over the
    /// picture the moment the pointer touched the top of the screen.
    private static func watchFullScreenForChrome() {
        guard chromeObserver == nil else { return }
        // `@Sendable` with `assumeIsolated` inside, same as FullScreenGuard's
        // observers: a bare main-actor closure compiles here and is rejected
        // by CI's older toolchain.
        let reapply: @Sendable (Notification) -> Void = { _ in
            MainActor.assumeIsolated { applyChrome() }
        }
        chromeObserver = NotificationCenter.default.addObserver(
            forName: FullScreenGuard.transitionEndedNotification, object: nil, queue: .main, using: reapply
        )
    }

    private static func applyChrome() {
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            main?.standardWindowButton(kind)?.isHidden = trafficLightsHidden
        }
        // In fullscreen the buttons live in AppKit's own auto-hiding strip,
        // which draws a band across the top of the picture. Hiding the
        // buttons leaves the band: an empty bar over the video that also
        // sits exactly where the player's top bar takes its hover.
        //
        // Hiding the titlebar container takes the buttons and the title with
        // it, and still leaves a seam: measured on a 1512pt-wide screen with
        // the menu bar revealed, everything 28.7pt below the menu bar's
        // bottom edge was darkened to 0.81 of its brightness, with a hard
        // edge at the strip's bottom. That is the host window AppKit builds
        // the strip in, not the container inside it, so the whole window goes
        // to alpha 0. The cost is the reveal-to-exit affordance during
        // playback; Escape, F and the player's own chrome all still leave
        // fullscreen.
        applyStripHide()
        let windows = NSApp.windows
            .filter { $0 !== main && $0.isVisible }
            .map { "\(type(of: $0)) alpha \(String(format: "%.2f", $0.alphaValue)) \(Int($0.frame.origin.y))+\(Int($0.frame.height))" }
        PlayerLog.write("[chrome] traffic lights \(trafficLightsHidden ? "hidden" : "shown"), other windows: \(windows.isEmpty ? "none" : windows.joined(separator: ", "))")
    }

    /// Whether the strip should currently be out of the way at all.
    private static var stripShouldHide: Bool {
        trafficLightsHidden && (main?.styleMask.contains(.fullScreen) ?? false)
    }

    private static func applyStripHide() {
        let hide = stripShouldHide
        titlebarContainer()?.isHidden = hide
        // The content view, not the window's alpha: AppKit animates that
        // alpha back to 1 itself on every reveal, so a window set to 0 came
        // back for the length of the slide-down and the poll below only
        // caught it up to half a second later ("it still appears for a second
        // before it disappears"). Nothing re-shows the content view, so the
        // strip slides down empty.
        //
        // Restored through a reference kept from the hide, not through
        // another lookup: once the window is out of fullscreen the buttons
        // belong to it again and the host is unreachable, so a lookup-based
        // restore silently missed and the next fullscreen with no stream in
        // it got the empty strip.
        if hide {
            let host = fullScreenStripHost()
            host?.contentView?.isHidden = true
            hiddenStripHost = host
        } else {
            hiddenStripHost?.contentView?.isHidden = false
            hiddenStripHost = nil
        }
        if hide { startStripWatch() } else { stopStripWatch() }
    }

    private static weak var hiddenStripHost: NSWindow?
    private static var stripWatch: Timer?

    /// AppKit builds and orders in the strip's host window when the pointer
    /// reaches the top of the screen, which is long after the fullscreen
    /// transition this class listens to -- and it posts nothing when it does,
    /// so a hide applied at the transition is applied to a window that does
    /// not exist yet. Polled rather than swizzled: one comparison every half
    /// second against a window that is usually nil, only while a stream is
    /// up in fullscreen.
    private static func startStripWatch() {
        guard stripWatch == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard stripShouldHide else { return stopStripWatch() }
                titlebarContainer()?.isHidden = true
                guard let host = fullScreenStripHost() else { return }
                hiddenStripHost = host
                guard let content = host.contentView, !content.isHidden else { return }
                content.isHidden = true
                PlayerLog.write("[chrome] strip content view was back; hidden again")
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        stripWatch = timer
    }

    private static func stopStripWatch() {
        stripWatch?.invalidate()
        stripWatch = nil
    }

    /// The window AppKit builds the fullscreen titlebar strip in. Nil in a
    /// windowed player, where the buttons belong to the window itself and
    /// there is no strip to take out.
    private static func fullScreenStripHost() -> NSWindow? {
        guard let host = main?.standardWindowButton(.closeButton)?.window, host !== main else { return nil }
        return host
    }

    /// The view AppKit draws the titlebar band in, found by class name
    /// because nothing public vends it. Walked up from the close button
    /// rather than down from the content view: in fullscreen the strip is
    /// hosted outside the window's own view tree.
    private static func titlebarContainer() -> NSView? {
        guard var view = main?.standardWindowButton(.closeButton)?.superview else { return nil }
        while !String(describing: type(of: view)).contains("TitlebarContainer"), let parent = view.superview {
            view = parent
        }
        return String(describing: type(of: view)).contains("TitlebarContainer") ? view : nil
    }
}
#endif

@Observable
@MainActor
public final class PlayerController {
    /// Written from four places (the transport methods below, mpv's own
    /// `pause` observer in `MpvSurface`, and `AppModel.resolveAndPlay`), so
    /// anything that has to follow every pause edge listens here rather
    /// than at each writer. Fires on real transitions only: `resolveAndPlay`
    /// assigns `true` twice per play and the mpv observer echoes back the
    /// value a transport method just set.
    public var isPlaying: Bool = true {
        didSet {
            guard oldValue != isPlaying else { return }
            onPlayingStateChange?(isPlaying)
            // The auto-hide gives up when it fires on a paused player, and
            // nothing re-armed it when playback went on without a press: the
            // hold during the TV's mode switch, a wake, a stall. On the box
            // the controls then stayed until a button was pressed (owner:
            // "the ui sometimes just stays up").
            if isPlaying, areControlsVisible { showControlsBriefly() }
            #if os(macOS)
            cast.playingChanged(isPlaying)
            #endif
        }
    }
    #if os(macOS)
    /// Play on TV. Lives as long as this controller, which is the app.
    let cast = CastSession()
    #endif
    /// While casting the window is a remote, not a picture: hiding its
    /// controls hid the remote.
    var isCasting: Bool {
        #if os(macOS)
        cast.isActive
        #else
        false
        #endif
    }
    /// A blocking read of one mpv property, for code outside the surface
    /// that needs live values the controller does not mirror (the cast
    /// encoder's source URL, subtitle track and exact `time-pos`). Wired by
    /// the coordinator; nil while no player is running.
    public var onReadProperty: (@Sendable (_ name: String) -> String?)?
    public var onPlayingStateChange: (@MainActor (_ isPlaying: Bool) -> Void)?
    public var currentTime: Double = 0.0 // seconds
    /// The last chapter of a file has no next chapter to end at, so its
    /// window is bounded by the duration — which mpv reports through its own
    /// property observer, sometimes after `MPV_EVENT_FILE_LOADED` has already
    /// handed over the chapter list. Recomputing here is what gives a
    /// trailing "Preview" chapter a window at all.
    public var duration: Double = 0.0 { // seconds
        didSet {
            guard duration != oldValue, !chapters.isEmpty else { return }
            chapterWindows = PlayerChapters.skipWindows(chapters: chapters, duration: duration)
            applySkipSources()
        }
    }
    public var title: String = ""
    /// The show's cover, set with the Now Playing tile; the cast remote
    /// view shows it while the picture is on the TV.
    public var coverURL: URL?
    public var episodeNumber: Int = 1
    /// The episode's own title (AniZip's, same source `EpisodeItem.title`
    /// reads elsewhere) — separate from `title`, which is the show's.
    public var episodeTitle: String = ""

    // Displayed video size, after the filter chain as well as rotation and
    // pixel aspect ratio, reported by mpv once the file's opened. The overlay chrome needs this to
    // position itself against the actual letterboxed video rect rather than
    // the whole window — a MacBook's screen aspect ratio rarely matches the
    // video's, so anything padded from the window's own edges (rather than
    // the video's) sits partly over a black bar instead of over the frame.
    public var videoDisplayWidth: Double?
    public var videoDisplayHeight: Double?
    /// The decoder's own size, before the filter chain. Only a fallback:
    /// `video-out-params` is what is actually on screen and is what the
    /// chrome has to lay out against, but nothing guarantees a given vo
    /// populates it, and a nil aspect puts the chrome back on the window's
    /// edges instead of the picture's. Worth one extra observed property to
    /// not depend on that.
    public var decodedDisplayWidth: Double?
    public var decodedDisplayHeight: Double?
    public var videoAspectRatio: Double? {
        if let w = videoDisplayWidth, let h = videoDisplayHeight, w > 0, h > 0 {
            return w / h
        }
        guard let w = decodedDisplayWidth, let h = decodedDisplayHeight, w > 0, h > 0 else { return nil }
        return w / h
    }

    /// The video surface's own real on-screen size (`MpvMetalView.bounds`),
    /// reported directly by that view rather than measured a second time via
    /// a separate SwiftUI `GeometryReader` — see `reportContainerSize`'s doc
    /// comment on why the two can disagree.
    public var videoContainerSize: CGSize = .zero

    public var isBuffering: Bool = false
    // 0-100, or nil before mpv has reported anything — mirrors mpv's own
    // "cache-buffering-state" property so the spinner can say something
    // (buffering is driven by the torrent pre-buffer gate in core, which is
    // seconds not milliseconds; a bare spinner reads as hung over that long).
    public var bufferingPercent: Int? = nil
    /// What mpv holds in its own demuxer cache, in seconds
    /// (`demuxer-cache-state/seekable-ranges`). Bounded by the 128 MB
    /// cache window, so on its own it understates a torrent that has
    /// fetched far ahead of the playhead.
    public var mpvBufferedRanges: [BufferedSpan] = []
    /// What the torrent has on disk, as fractions of the file. A byte
    /// fraction is not a time fraction on a VBR encode, but the bitfield
    /// is the only map there is and a few seconds of slack still draws a
    /// truthful bar; mpv's ranges above are exact where they overlap.
    public var torrentBufferedFractions: [BufferedSpan] = []
    /// The seek bar's buffered segments: the two sources above merged, in
    /// seconds. Empty until the duration is known.
    public var bufferedRanges: [BufferedSpan] {
        guard duration > 0 else { return [] }
        let scaled = torrentBufferedFractions.map {
            BufferedSpan(start: $0.start * duration, end: $0.end * duration)
        }
        // A swarm delivers pieces out of order, so the raw map is dozens
        // of runs a few seconds long with gaps between: drawn as-is the bar
        // was a dashed line. Gaps under 1.5% of the runtime close (a
        // 24-minute episode: 22s, about two pieces still in flight) and
        // runs under 0.4% (a couple of pixels) are dropped; both are noise
        // to a viewer asking where a seek can land.
        let gap = duration * 0.015
        let minimum = duration * 0.004
        return BufferedSpan.merged(mpvBufferedRanges + scaled, closingGapsUnder: gap)
            .filter { $0.end - $0.start >= minimum }
    }
    public var volume: Double = 1.0 // 0 to 1
    public var isMuted: Bool = false
    public var playbackRate: Double = 1.0

    // Anime4K, one on/off toggle: the player bar's button and Settings
    // both write the `anicat_gpu_upscaling` default this mirrors.
    public var isAnime4KEnabled: Bool = true

    /// `anicat_frame_interpolation`, off unless the viewer turns it on.
    public var isInterpolationEnabled: Bool = UserDefaults.standard.bool(forKey: "anicat_frame_interpolation")

    /// `anicat_smooth_readout`: a line on the video naming what `smooth_vt` last let
    /// through, a generated frame or the original drawing. Toggled in Info and options.
    public var showsSmoothReadout: Bool = UserDefaults.standard.bool(forKey: "anicat_smooth_readout") {
        didSet { UserDefaults.standard.set(showsSmoothReadout, forKey: "anicat_smooth_readout") }
    }

    /// VideoToolbox's frame-rate conversion and optical flow, which `smooth_vt` runs on:
    /// macOS 26 and Apple silicon. The Mac player is the only one offering it.
    /// The linked FFmpeg must carry the filter too: against a libavfilter without it,
    /// `vf add` still returned success, the chain failed at the next reconfig ("No such
    /// filter: 'smooth_vt'") and mpv played with no video output at all.
    public static let smoothMotionSupported: Bool = {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            return avfilter_get_by_name("smooth_vt") != nil
                && VTFrameRateConversionConfiguration.isSupported && VTOpticalFlowConfiguration.isSupported
        }
        #endif
        return false
    }()

    /// Anime only, like Anime4K: interpolated live action reads as the soap-opera look.
    public var isSmoothMotionActive: Bool { isInterpolationEnabled && Self.smoothMotionSupported && !isLiveAction }

    /// The playing title is a TMDB film or series, set by `AppModel` with
    /// the title. Anime4K's restore and upscale networks are trained on
    /// line art; over a photographed picture they sharpen skin and film
    /// grain into ringing, so the chain runs on anime only. No resolution
    /// gate beside it: anime does not ship above 1080p.
    public var isLiveAction: Bool = false

    /// Whether reaching the end of an episode should start the next one
    /// automatically. Read by `AppModel.handlePlaybackPositionChange`, set
    /// from the player's own toggle button (see `PlayerBottomBar`) — same
    /// direct-`UserDefaults` pattern as `isAnime4KEnabled` above, session
    /// state on this object with the default mirrored in on init.
    public var autoPlayNextEnabled: Bool = true {
        didSet { UserDefaults.standard.set(autoPlayNextEnabled, forKey: "anicat_autoplay_next") }
    }

    public func toggleAutoPlayNext() {
        autoPlayNextEnabled.toggle()
        flashHUD(autoPlayNextEnabled ? "Autoplay next on" : "Autoplay next off", symbol: "play.square.stack")
    }

    public var activeAnime4KPreset: Anime4KPreset {
        get { isAnime4KEnabled ? .on : .off }
        set { isAnime4KEnabled = (newValue != .off) }
    }

    // Episode navigation: set by whoever owns the episode list (AppModel).
    // Kept as optional callbacks + flags rather than the controller reaching
    // back into AppModel, same pattern as onSeek/onSetPause below.
    public var onNextEpisode: (@Sendable () -> Void)?
    public var onPreviousEpisode: (@Sendable () -> Void)?
    public var onSelectEpisode: (@Sendable (_ episodeNumber: Int) -> Void)?
    public var hasNextEpisode: Bool = false
    public var hasPreviousEpisode: Bool = false
    public var episodeList: [MediaDetailView.EpisodeItem] = []

    // Volume/mute/speed callbacks — mirror onSeek/onSetPause: state lives
    // here so the UI can bind to it, the actual mpv property set is wired by
    // MpvSurface's coordinator once it has a live handle.
    public var onSetVolume: (@Sendable (_ volume: Double) -> Void)?
    public var onSetMuted: (@Sendable (_ muted: Bool) -> Void)?
    public var onSetSpeed: (@Sendable (_ rate: Double) -> Void)?
    /// Re-reads normalize and dialogue boost into mpv's `af` mid-file; at
    /// load it is read anyway.
    public var onAudioFilterChanged: (@Sendable () -> Void)?
    public nonisolated static let dialogueBoostKey = "anicat_dialogue_boost"
    /// Drops or restores the video track while audio keeps going. iOS
    /// terminates a process that submits Metal work from the background,
    /// and mpv's vo renders on its own thread with no idea the app was
    /// pocketed -- so a backgrounded episode either loses its picture
    /// (`vid=no`) or loses the whole process. Wired by the coordinator
    /// like the others; `AudioSessionCoordinator` is the caller.
    public var onSetVideoEnabled: (@Sendable (_ enabled: Bool) -> Void)?
    /// mpv's `sub-scale`. Wired by the coordinator; the value lives in
    /// UserDefaults so a new file and a new session start at the size the
    /// viewer picked, and 1.0 leaves the release's own typesetting alone.
    public var onSetSubtitleScale: (@Sendable (_ scale: Double) -> Void)?
    public static let subtitleScaleKey = "anicat_subtitle_scale"
    public static var subtitleScaleSetting: Double {
        let stored = UserDefaults.standard.double(forKey: subtitleScaleKey)
        return stored > 0 ? stored : 1.0
    }
    public func setSubtitleScale(_ scale: Double) {
        UserDefaults.standard.set(scale, forKey: Self.subtitleScaleKey)
        onSetSubtitleScale?(scale)
    }
    /// Raises the dialogue by `share` of the picture's height, 0 to put it
    /// back. The TV's controls cover the bottom fifth of the screen, and the
    /// subtitle line was drawn straight across the transport buttons.
    /// Wired by the coordinator, which redraws the current style with it.
    public var onLiftSubtitles: (@Sendable (_ share: Double) -> Void)?
    public func liftSubtitles(by share: Double) {
        onLiftSubtitles?(share)
    }
    /// The look picked in Settings > Playback (`SubtitleStyle`). Wired by the
    /// coordinator; applied on every new file too, from the stored value.
    public var onSetSubtitleStyle: (@Sendable (_ style: SubtitleStyle) -> Void)?

    // Rotate video 90 degrees — mirrors the mpv Lua script's "sideways mode"
    // (Shift+V) in the Tauri build: 0 = off, 1 = 90 CW, 2 = 90 CCW. Session-
    // only, tracks how the screen is physically turned right now rather than
    // a per-show preference, same reasoning as the Lua version.
    public var sidewaysState: Int = 0
    public var onCycleSideways: (@MainActor () -> Void)?

    /// Pinch to fill on the phone: mpv's `panscan` at 1, cropping a 16:9
    /// picture to the 19.5:9 screen instead of pillarboxing it. Session-only
    /// like the system player's zoom; the coordinator puts it back to fit
    /// when it tears down.
    public var isFillingScreen: Bool = false
    /// `crop` is the share of the picture's height cut off each edge, which
    /// the coordinator lifts the dialogue by.
    public var onSetFillScreen: (@Sendable (_ fill: Bool, _ crop: Double) -> Void)?

    /// Apple TV zoom for films wider than the screen, as mpv's `panscan`:
    /// 0 shows the whole picture, 1 fills the height and crops the sides.
    /// Steps between, because the owner wanted to give up "a few bits" of
    /// the sides for some of the height, not all or nothing. Kept for the
    /// session, so the next film opens at the same step.
    public var zoomAmount: Double = 0
    public var onSetPanscan: (@Sendable (_ amount: Double) -> Void)?
    public func setZoom(_ amount: Double) {
        zoomAmount = amount
        onSetPanscan?(amount)
    }
    public func setFillScreen(_ fill: Bool) {
        isFillingScreen = fill
        onSetFillScreen?(fill, fill ? fillCrop : 0)
    }

    /// 0.091 for 16:9 on the 17 Pro's 2.17:1. Zero for a picture already
    /// wider than the screen: filling that crops the sides, and the dialogue
    /// at the bottom stays where it was.
    var fillCrop: Double {
        #if os(iOS)
        let bounds = UIScreen.main.bounds
        let screen = max(bounds.width, bounds.height) / max(min(bounds.width, bounds.height), 1)
        guard let video = videoAspectRatio, screen > video else { return 0 }
        return (1 - video / screen) / 2
        #else
        return 0
        #endif
    }

    /// The playing swarm as one short line ("6 peers · 2.3 MB/s"), nil for
    /// a file with no swarm behind it. The stall spinner only had mpv's
    /// cache percentage, which sits at the same number whether the swarm is
    /// slow or gone.
    public var onFetchSwarmSummary: (@Sendable (_ completion: @escaping @Sendable @MainActor (String?) -> Void) -> Void)?

    // Skip windows (chapters first, AniSkip filling what chapters left).
    public var introStartTime: Double? = nil
    public var introEndTime: Double? = nil
    public var isIntroActive: Bool = false
    public var outroStartTime: Double? = nil
    public var outroEndTime: Double? = nil
    public var isOutroActive: Bool = false
    /// mpv's `chapter-list` for the loaded file, in file order. Kept whole
    /// rather than only the skippable entries: the seek bar draws a tick per
    /// chapter and the hover tooltip names whichever one the pointer is over,
    /// and neither cares whether it is skippable.
    public var chapters: [PlayerChapter] = []
    /// What the chapters named. Empty for a release with no chapters, which
    /// is when AniSkip is the only source.
    public var chapterWindows: [SkipWindow] = []
    /// The window `currentTime` is inside, if any, and the one the Skip pill
    /// is showing for (which starts two seconds earlier — see
    /// `SkipWindow.isPending`).
    public var activeSkipWindow: SkipWindow?
    public var pendingSkipWindow: SkipWindow?
    /// Set for a moment after auto-skip jumps a window, so the player can say
    /// what it just skipped. Auto-skip is otherwise completely silent, and a
    /// video that jumps ninety seconds with no explanation reads as a seek
    /// bug rather than a feature.
    public var skipFlashLabel: String?
    /// The relative seek that just happened, for the badge over the
    /// picture. `token` changes on every seek so two jumps in the same
    /// direction re-run the badge's transition rather than merging.
    public struct SeekFlash: Equatable, Sendable {
        public let delta: Double
        public let token: Int
    }
    public private(set) var seekFlash: SeekFlash?
    private var seekFlashTask: Task<Void, Never>?
    private var seekFlashCount = 0
    /// What a toggle just did, shown in the top bar for a moment. The icon's tint change alone went unnoticed ("i need some
    /// visual confirmation"): the icons are 14 pt in a corner and the eye
    /// is on the picture.
    public struct HUDFlash: Equatable, Sendable {
        public let symbol: String
        public let text: String
        public let token: Int
    }
    public private(set) var hudFlash: HUDFlash?
    private var hudFlashTask: Task<Void, Never>?
    private var hudFlashCount = 0

    public func flashHUD(_ text: String, symbol: String) {
        // The message is shown in the top bar now, so the bar has to be up
        // for a keyboard toggle made with the controls hidden.
        showControlsBriefly()
        hudFlashCount += 1
        hudFlash = HUDFlash(symbol: symbol, text: text, token: hudFlashCount)
        hudFlashTask?.cancel()
        hudFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            self?.hudFlash = nil
        }
    }
    private var skipFlashTask: Task<Void, Never>?
    /// The last AniSkip answer for this episode, kept so a chapter list that
    /// arrives after it (or a `setChapters` on a later file) can be merged
    /// against it rather than having overwritten it. Chapters win per kind:
    /// a release that chapters its opening but not its ending still gets the
    /// ending from AniSkip.
    private var aniSkipTimes: AniSkipClient.SkipTimes?
    /// Which windows auto-skip has already jumped, keyed by start time at
    /// 0.1 s resolution. Without a guard per window, seeking backward into an
    /// already-skipped opening (scrubbing, rewatching the sequence) would
    /// immediately auto-skip forward again with no way to actually watch it.
    private var skippedWindowKeys: Set<Int> = []

    /// The chapter windows auto-skip may act on. Drops an "Intro" chapter
    /// that AniSkip contradicts: when the only opening the chapters name is
    /// the alias and AniSkip's opening overlaps it by less than half, the
    /// chapter is the cold open and AniSkip has the song. Measured against
    /// nothing (no AniSkip answer) the chapter stands.
    private var trustedChapterWindows: [SkipWindow] {
        guard let intro = chapterWindows.first(where: { $0.kind == .opening }),
              SkipKind.isIntroAlias(intro.chapterTitle),
              let start = aniSkipTimes?.introStart, let end = aniSkipTimes?.introEnd, end > start
        else { return chapterWindows }
        let overlap = max(0, min(intro.end, end) - max(intro.start, start))
        guard overlap < 0.5 * (intro.end - intro.start) else { return chapterWindows }
        return chapterWindows.filter { $0 != intro }
    }

    /// Every window in play, chapters plus whatever AniSkip filled in.
    public var skipWindows: [SkipWindow] {
        let chapterWindows = trustedChapterWindows
        var windows = chapterWindows
        let fallback = fallbackTimes
        if !chapterWindows.contains(where: { $0.kind == .opening }),
           let start = fallback?.introStart, let end = fallback?.introEnd, end > start {
            windows.append(SkipWindow(start: start, end: end, kind: .opening))
        }
        if !chapterWindows.contains(where: { $0.kind == .ending }),
           let start = fallback?.outroStart, let end = fallback?.outroEnd, end > start {
            windows.append(SkipWindow(start: start, end: end, kind: .ending))
        }
        return windows.sorted { $0.start < $1.start }
    }

    /// Whether the player is currently shrunk into the corner. Mirrored in
    /// from `PlayerView` because the next-episode card must not arm behind a
    /// mini-player: the card is where Cancel lives, and a countdown running
    /// somewhere the viewer cannot see or stop is worse than no card at all.
    /// A minimized player falls back to `AppModel`'s own end-of-episode
    /// auto-next, exactly as before this card existed.
    public var isMiniPlayerActive: Bool = false

    /// Where the ambient glow's picture is coming from right now. The
    /// episode still is the base and is always fetched; frame sampling
    /// replaces it once a `screenshot-raw` has come back cheaply enough, and
    /// hands back to it if the sampler gives up.
    public enum AmbientSource: Sendable, Equatable {
        case none
        case thumbnail
        case frame
    }
    /// Replaced up to 15 times a second while the glow samples. Read it
    /// only from the view that draws the glow: every view that reads it in
    /// its body is re-evaluated at that rate, and the player view read it
    /// (for a yes/no) five times, so the whole chrome, its geometry and its
    /// menus rebuilt with every sample. Anything that only needs to know
    /// whether there is a glow reads `hasAmbientFrame`.
    public private(set) var ambientFrame: AmbientFrame? {
        didSet {
            let has = ambientFrame != nil
            if has != hasAmbientFrame { hasAmbientFrame = has }
        }
    }
    /// Whether `ambientFrame` is set. Changes once per episode, not per
    /// sample, which is why the chrome reads this and not the frame.
    public private(set) var hasAmbientFrame = false
    public private(set) var ambientSource: AmbientSource = .none
    /// Black bars burned into the frame itself, which the container never
    /// reports — see `AmbientContentInset`. The glow rect is the video rect
    /// with this taken off, so the bands light the encoded bars too instead
    /// of stopping at the window's own letterbox.
    public private(set) var ambientContentInset: AmbientContentInset = .zero
    /// The bars the chrome lays out against: `ambientContentInset` after
    /// `PlayerView.ChromeInsetHold`, so a dark shot does not move the
    /// controls' scrim. The glow keeps the raw inset; on a black shot the
    /// bands it lights are black either way.
    public private(set) var chromeContentInset: AmbientContentInset = .zero
    private var chromeInsetHold = PlayerView.ChromeInsetHold()
    /// Monotonic, never reset: it is the cross-fade's identity, and a
    /// counter that restarted per episode would make the first frame of a
    /// new episode compare equal to the last of the old one and swap with no
    /// fade at all.
    private var ambientFrameCount = 0
    /// The episode still, held so `ambientSamplingStopped` has something to
    /// fall back to an hour into a session.
    private var ambientStill: CGImage?

    /// A frame the sampler just took. Always wins: it is the live picture.
    public func setAmbientFrame(_ image: CGImage, inset: AmbientContentInset = .zero) {
        ambientFrameCount += 1
        ambientFrame = AmbientFrame(id: ambientFrameCount, image: image)
        // Assigned only on a change: `@Observable` announces every set,
        // equal value or not, and the chrome reads both of these, so an
        // unconditional write here re-evaluated it on every sample as surely
        // as reading the frame did.
        if ambientContentInset != inset { ambientContentInset = inset }
        if chromeInsetHold.offer(inset, at: CACurrentMediaTime()), chromeContentInset != chromeInsetHold.current {
            chromeContentInset = chromeInsetHold.current
        }
        if ambientSource != .frame { ambientSource = .frame }
    }

    /// Set by the player from the playing episode's still, once per episode.
    public func setAmbientStill(_ image: CGImage?) {
        ambientStill = image
        guard ambientSource != .frame else { return }
        showAmbientStill()
    }

    /// Frame sampling gave up (too slow, or unsupported by this build of
    /// mpv). Falls back to whatever the episode still produced.
    public func ambientSamplingStopped() {
        guard ambientSource == .frame else { return }
        showAmbientStill()
    }

    private func showAmbientStill() {
        // The still is the episode's poster frame, not the picture on
        // screen: whatever bars the last sampled frame had say nothing
        // about it, and left in place they held the bands off the window's
        // own letterbox edge.
        ambientContentInset = .zero
        chromeInsetHold.reset()
        chromeContentInset = .zero
        guard let ambientStill else {
            ambientFrame = nil
            ambientSource = .none
            return
        }
        ambientFrameCount += 1
        ambientFrame = AmbientFrame(id: ambientFrameCount, image: ambientStill)
        ambientSource = .thumbnail
    }
    public var nextEpisodeCountdown = NextEpisodeCountdown()
    /// How long before the end the card comes up for a file with no outro
    /// window from either source.
    public static let countdownTailSeconds: Double = 30

    // Progress & Playback callbacks for real SQLite recording and libmpv sync
    public var onPositionChange: (@MainActor (_ currentTime: Double, _ duration: Double) -> Void)?
    /// True from the moment `AppModel.resolveAndPlay` commits to a new
    /// episode until mpv reports `MPV_EVENT_FILE_LOADED` for it. mpv keeps
    /// emitting the *outgoing* file's time-pos for the whole resolve (0 to
    /// 10 s, at its last second), and `resolveAndPlay` has already reset
    /// the per-episode flags and moved `episodeNumber` on. Delivered, that
    /// tick read as "episode N+1 is at 99.8%": the 85% line marked the new
    /// episode watched on AniList and the 75% line preloaded N+2, both
    /// within a second of N+1 starting. Position, duration and pause
    /// updates are dropped while this is set.
    public var awaitingNewFile: Bool = false {
        // A seek into the outgoing file is not one the next will reach.
        didSet { if awaitingNewFile { seekLanding = nil } }
    }
    public var onPlaybackStopped: (@MainActor () -> Void)?
    /// mpv gave up on the file: a load error, or an end-of-file far short
    /// of the duration, which is what a stream whose source died mid-episode
    /// looks like from here (the range server stops
    /// answering, the demuxer reads EOF, mpv reports a normal end). Before
    /// this the dead stream was recorded as a finished episode: the position
    /// jumped to the duration, AniList was marked, auto-next armed.
    public var onPlaybackFailed: (@MainActor (_ message: String) -> Void)?
    /// One report per file: `eof-reached` and `MPV_EVENT_END_FILE` both
    /// arrive for one dead stream. Reset by the surface on file-loaded.
    public var playbackFailureReported = false

    public func reportPlaybackFailure(_ message: String) {
        guard !playbackFailureReported else { return }
        playbackFailureReported = true
        onPlaybackFailed?(message)
    }

    /// Where mpv's own clock has been on the loaded file: the first and the
    /// furthest `time-pos` it reported. `currentTime` is not that. A resolve
    /// writes the resume point into it before any frame exists, and the end
    /// of file writes the duration into it, so a stream that never played a
    /// frame could read as finished: a dead Buddy Daddies 03 on the
    /// simulator was recorded 1440 of 1440, completed, and moved the
    /// owner's AniList progress (2026-09-23). Written per tick, read at a
    /// handful of decisions, so kept out of observation.
    @ObservationIgnored public private(set) var playedFrom: Double?
    @ObservationIgnored public private(set) var playedTo: Double = 0

    /// Seconds of the file mpv actually moved through, seeks included: a
    /// scrub to the credits that then plays out is a finished episode, a
    /// stall at the resume point is not.
    public var secondsActuallyPlayed: Double {
        playedFrom.map { max(0, playedTo - $0) } ?? 0
    }

    public func notePlayedPosition(_ position: Double) {
        if playedFrom == nil { playedFrom = position }
        if position > playedTo { playedTo = position }
    }

    public func resetPlayedSpan() {
        playedFrom = nil
        playedTo = 0
    }

    /// An end this far before the duration is a dead stream, not a finale.
    /// 120s plus 5%: a container can overstate its duration by tens of
    /// seconds (one release reported 1407s for 1380s of video), and the
    /// slack has to clear that without also clearing a stream that died
    /// two minutes in.
    nonisolated static func isEarlyEnd(position: Double, duration: Double) -> Bool {
        guard duration > 0 else { return false }
        let remaining = duration - position
        return remaining > 120 && remaining > duration * 0.05
    }
    public var onSeek: (@Sendable (_ seconds: Double) -> Void)?
    public var onSetPause: (@Sendable (_ paused: Bool) -> Void)?
    public var isScrubbing: Bool = false

    // Info / more-options menu: the audio and subtitle pickers. Not state
    // on this object — the list only means anything for the file mpv has
    // open right now, so the popover asks for it when it opens rather than
    // something keeping a copy in step with every load.
    /// Answers through `completion`, on the main actor, for the same reason
    /// `onSelectAudioLanguage` does: the walk behind it is one blocking mpv
    /// property read per field per track, each waiting on mpv's core lock,
    /// and a release with a dozen subtitle tracks is well over a hundred of
    /// them.
    public var onFetchTracks: (@Sendable (_ completion: @escaping @Sendable @MainActor (_ audio: [PlayerTrack], _ subtitle: [PlayerTrack]) -> Void) -> Void)?
    /// Decoder, cache and frame-drop readings for the stream details panel.
    /// Off the main thread for the same reason as `onFetchTracks`.
    public var onFetchMpvDetails: (@Sendable (_ completion: @escaping @Sendable @MainActor ([StreamDetailRow]) -> Void) -> Void)?
    /// The filter's tag on the last frame it output, for the readout.
    public var onFetchSmoothFrame: (@Sendable (_ completion: @escaping @Sendable @MainActor (String?) -> Void) -> Void)?
    /// The playing torrent's swarm, set by `AppModel` (this module's
    /// controller does not see the engine's types).
    public var onFetchTorrentDetails: (@Sendable (_ completion: @escaping @Sendable @MainActor ([StreamDetailRow]) -> Void) -> Void)?
    /// Moves the playing URL to the range server's current port (the
    /// engine binds a new one when the old listener stopped answering) and
    /// hands back the URL to load. Set by `AppModel`, called on wake.
    public var onRefreshStreamURL: (@Sendable (_ completion: @escaping @Sendable @MainActor (String?) -> Void) -> Void)?
    public var onSelectAudioTrack: (@Sendable (_ id: String) -> Void)?
    /// `nil` is the Off row.
    public var onSelectSubtitleTrack: (@Sendable (_ id: String?) -> Void)?

    /// What this title was last watched with, by language rather than by
    /// track id — ids mean nothing across releases, and the next episode is
    /// a different file from a possibly different group. `AppModel` fills it
    /// from the registry before the stream URL reaches mpv, and `MpvSurface`
    /// applies it on `MPV_EVENT_FILE_LOADED`.
    public struct TrackMemory: Sendable, Equatable {
        public var audioLang: String?
        public var subtitleLang: String?
        /// The track's own name, for a pack shipping two tracks of one
        /// language ("Signs & Songs" beside "Full Subtitles") — the lang
        /// alone cannot tell those apart.
        public var subtitleTitle: String?

        public init(audioLang: String? = nil, subtitleLang: String? = nil, subtitleTitle: String? = nil) {
            self.audioLang = audioLang
            self.subtitleLang = subtitleLang
            self.subtitleTitle = subtitleTitle
        }

        public var isEmpty: Bool {
            audioLang == nil && subtitleLang == nil && subtitleTitle == nil
        }
    }

    public var titleTrackMemory: TrackMemory?
    /// Persists `titleTrackMemory` against the playing title. `nil` is
    /// "forget this title". AppModel owns it: this controller knows the
    /// episode number but not the catalog id the row is keyed by.
    public var onRecordTrackMemory: (@Sendable (_ memory: TrackMemory?) -> Void)?

    /// Records an audio track the viewer picked by hand, merged into
    /// whatever this title already remembers.
    ///
    /// Merged rather than built fresh because the engine takes all three
    /// fields in one call: an audio pick written with a nil subtitle would
    /// forget a subtitle chosen ten minutes earlier. Reading the other half
    /// back off the track list instead is no good either — `refreshTracks`
    /// documents that mpv's selection flags are still the pre-switch ones
    /// for a quarter of a second after a pick.
    public func rememberAudioTrack(_ track: PlayerTrack) {
        var memory = titleTrackMemory ?? TrackMemory()
        memory.audioLang = track.lang
        commit(memory)
    }

    /// `nil` is the Off row, which forgets the subtitle half rather than
    /// pretending to round-trip: a stored row with no language and no title
    /// is indistinguishable from no memory at all, so "off" and "never
    /// chose" cannot both be spelled.
    public func rememberSubtitleTrack(_ track: PlayerTrack?) {
        var memory = titleTrackMemory ?? TrackMemory()
        memory.subtitleLang = track?.lang
        memory.subtitleTitle = track?.title
        commit(memory)
    }

    /// "Forget track choices for this title" — the next play falls back to
    /// the global Sub/Dub rule.
    public func forgetTrackMemory() {
        titleTrackMemory = nil
        onRecordTrackMemory?(nil)
    }

    private func commit(_ memory: TrackMemory) {
        titleTrackMemory = memory.isEmpty ? nil : memory
        onRecordTrackMemory?(titleTrackMemory)
    }

    // The release picker, wired to the same engine call the detail page's
    // "Stream Servers" popover uses. AppModel owns it: this controller
    // knows the episode number but not the catalog id or the search title
    // the indexers have to be asked with.
    /// Answers with the releases and, separately, a message when the search
    /// itself failed — an empty list and a failed search are different
    /// things to say, and the popover has to say them differently.
    public var onListReleases: (@Sendable (_ completion: @escaping @Sendable @MainActor (_ releases: [MediaDetailView.ReleaseCandidateItem], _ failure: String?) -> Void) -> Void)?
    public var onSelectRelease: (@MainActor (_ name: String) -> Void)?
    /// The release the playing file was resolved from, when the viewer
    /// asked for one by name. `nil` after an ordinary play: the auto-pick
    /// races candidates inside the engine and nothing reports back which
    /// one won, so there is no honest row to tick.
    public var currentReleaseName: String?
    /// The release the engine remembers winning this episode's last resolve
    /// (`resolved_releases`), which it tries first without saying so. Filled
    /// with the release list, not per row: it is a registry read per call,
    /// and the popover re-renders its rows on every hover.
    public var rememberedReleaseName: String?
    /// What the engine is doing between Play and the first frame, as one
    /// short line ("Searching indexers", "Connecting to <release>",
    /// "Buffering at 2.1 MB/s"). `nil` outside a resolve, so the buffering
    /// label falls back to mpv's own percentage during a mid-episode stall.
    public var resolveStatus: String?
    /// Whole seconds since the resolve started, set only once it has run
    /// past two of them: a spinner with the same line under it for longer
    /// than that reads as frozen, and the count is what says it is not.
    public var resolveElapsedSeconds: Int?
    /// "Searching indexers  4s": the line with the count behind it, or the
    /// bare line while the count is still nil. Here rather than in each
    /// chrome so the Mac and the phone cannot format it two ways.
    public static func withElapsed(_ line: String, _ seconds: Int?) -> String {
        guard let seconds else { return line }
        return "\(line)  \(seconds)s"
    }
    /// Picks the audio track matching a Sub/Dub choice on the *loaded* file.
    /// Distinct from `onSelectAudioTrack`: `alang` only applies at file
    /// load, so switching the preference mid-episode has to select the
    /// track by language itself rather than by an id the caller would have
    /// had to read the track list to know. Answers whether a
    /// track in that language existed at all: most nyaa releases carry a
    /// single audio track, so the honest outcome of asking for a dub on one
    /// of those is "nothing here to switch to" — a caller that assumed
    /// success would light its Dub button up over unchanged Japanese audio,
    /// which is the bug this whole path exists to fix.
    /// Answers through `completion`, on the main actor, because the track
    /// walk behind it is a couple of dozen synchronous mpv property reads,
    /// each of which waits on mpv's core lock; done inline on the main
    /// thread that was a visible hitch on every press of the Sub/Dub row.
    public var onSelectAudioLanguage: (@Sendable (_ preferDub: Bool, _ completion: @escaping @Sendable @MainActor (Bool) -> Void) -> Void)?

    /// Fetch this same episode again, looking for a release in the other
    /// language. Offered only when `onSelectAudioLanguage` has just reported
    /// that the playing file carries no track in the language asked for:
    /// most nyaa releases are single-audio, so on those the Sub/Dub row could
    /// do nothing but change what the *next* episode searches for -- which
    /// reads as a switch that does not work.
    public var onReloadForAudioLanguage: (@MainActor (_ preferDub: Bool) -> Void)?
    /// Told once per loaded file whether its audio tracks carry the language
    /// the standing Sub/Dub preference asks for. A file that does not is the
    /// "Dual Audio" release with no English in it: the app looks for another
    /// release itself instead of playing the wrong language and waiting for
    /// the viewer to find the switch.
    public var onAudioChecked: (@MainActor (_ preferDub: Bool, _ lacks: Bool) -> Void)?
    /// The Info popover's "Block & find another" button. See `AppModel.rejectPlayingRelease`.
    public var onRejectRelease: (@MainActor () -> Void)?
    
    // Autohide controls timer & state
    public var areControlsVisible: Bool = true
    public var isMenuOpen: Bool = false {
        didSet { if oldValue && !isMenuOpen { menuClosedAt = .now } }
    }
    @ObservationIgnored private var menuClosedAt: ContinuousClock.Instant?

    /// True for a click that is only closing a menu. A popover dismisses on
    /// the mouse-down outside it and that same click still reaches the video,
    /// where it toggled pause -- the first click back on the picture paused
    /// the episode. Which side of the SwiftUI state flip the click lands on
    /// varies, so both "still open" and "closed an instant ago" count.
    var isDismissingMenu: Bool {
        if isMenuOpen { return true }
        guard let menuClosedAt else { return false }
        return ContinuousClock.now - menuClosedAt < .milliseconds(350)
    }
    /// Whether the pointer is resting on the top or the bottom bar. Tracked
    /// as two flags rather than one: SwiftUI can deliver the new bar's
    /// `onHover(true)` before the old bar's `onHover(false)`, and a single
    /// Bool written by both then ends up false with the pointer still on
    /// chrome.
    ///
    /// The player-wide `onContinuousHover` restarts the timer on every mouse
    /// move, so travelling towards a control already keeps the chrome up; a
    /// pointer that has *arrived* and stopped generates nothing, and at the
    /// 2s timeout the bar faded out from under a stationary cursor while the
    /// viewer was reading the button they were about to press.
    var isPointerOverTopBar: Bool = false
    var isPointerOverBottomBar: Bool = false
    var isPointerOverChrome: Bool { isPointerOverTopBar || isPointerOverBottomBar }
    private var autohideTask: Task<Void, Never>?

    public init(title: String = "", episodeNumber: Int = 1) {
        self.title = title
        self.episodeNumber = episodeNumber
        #if os(macOS)
        cast.controller = self
        #endif
        if UserDefaults.standard.object(forKey: "anicat_gpu_upscaling") != nil {
            self.isAnime4KEnabled = UserDefaults.standard.bool(forKey: "anicat_gpu_upscaling")
        }
        if UserDefaults.standard.object(forKey: "anicat_autoplay_next") != nil {
            self.autoPlayNextEnabled = UserDefaults.standard.bool(forKey: "anicat_autoplay_next")
        }
        if UserDefaults.standard.object(forKey: "anicat_autoskip") != nil {
            self.autoSkipEnabled = UserDefaults.standard.bool(forKey: "anicat_autoskip")
        }
        // Settings writes the same three keys through @AppStorage. This
        // controller lives for the whole app, so a copy taken at init was
        // the value for the rest of the session: flipping auto-skip or
        // auto-play in Settings mid-episode changed nothing in the player
        // until relaunch. Mirror the store back in when it changes; the
        // guards keep the didSet writes from ping-ponging.
        defaultsObserver = NotificationCenter.default.observeDefaultsChanges { [weak self] in
            guard let self else { return }
            let d = UserDefaults.standard
            if d.object(forKey: "anicat_autoplay_next") != nil,
               d.bool(forKey: "anicat_autoplay_next") != self.autoPlayNextEnabled {
                self.autoPlayNextEnabled = d.bool(forKey: "anicat_autoplay_next")
            }
            if d.object(forKey: "anicat_autoskip") != nil,
               d.bool(forKey: "anicat_autoskip") != self.autoSkipEnabled {
                self.autoSkipEnabled = d.bool(forKey: "anicat_autoskip")
            }
            if d.object(forKey: "anicat_gpu_upscaling") != nil,
               d.bool(forKey: "anicat_gpu_upscaling") != self.isAnime4KEnabled {
                self.isAnime4KEnabled = d.bool(forKey: "anicat_gpu_upscaling")
            }
            if d.bool(forKey: "anicat_frame_interpolation") != self.isInterpolationEnabled {
                self.isInterpolationEnabled = d.bool(forKey: "anicat_frame_interpolation")
            }
        }
    }

    // `nonisolated(unsafe)`: `deinit` is nonisolated and has to reach it.
    // Written once from `init` on the main actor, read once in deinit.
    @ObservationIgnored private nonisolated(unsafe) var defaultsObserver: NSObjectProtocol?

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    #if os(tvOS)
    private var lastPlayPause: (fromSystem: Bool, at: Date)?

    /// Set by the TV player: jumps to a pending scrub marker and says whether
    /// there was one. Since `audio-exclusive` the Siri Remote's Play/Pause
    /// arrives only as the system's pause command, never as the player's
    /// press; logged on the TV, a marker at 210.8 s ended as "[nowplaying]
    /// pause" with the episode left at 244 s: "it just places it like a
    /// minute infront of the marker".
    @ObservationIgnored var commitPendingScrub: (() -> Bool)?

    /// Whether this play or pause is new. The Siri Remote's Play/Pause can
    /// arrive twice, as a press in the player and as the system's command,
    /// and two toggles leave the episode as it was.
    func claimPlayPause(fromSystem: Bool) -> Bool {
        if let last = lastPlayPause, last.fromSystem != fromSystem, Date().timeIntervalSince(last.at) < 0.5 { return false }
        lastPlayPause = (fromSystem, Date())
        return true
    }
    #endif

    public func togglePlayPause() {
        isPlaying.toggle()
        showControlsBriefly()
        onSetPause?(!isPlaying)
        if !isPlaying {
            #if os(macOS)
            NSCursor.setHiddenUntilMouseMoves(false)
            #endif
            onPositionChange?(currentTime, duration)
        }
    }

    public func play() {
        if !isPlaying {
            isPlaying = true
            showControlsBriefly()
            onSetPause?(false)
        }
    }

    public func pause() {
        if isPlaying {
            isPlaying = false
            showControlsBriefly()
            #if os(macOS)
            NSCursor.setHiddenUntilMouseMoves(false)
            #endif
            onSetPause?(true)
            onPositionChange?(currentTime, duration)
        }
    }

    /// `showControls: false` is the Apple TV's left/right on the hidden
    /// player: brought up, the controls took focus onto the play button
    /// and only the first of several presses seeked.
    /// A seek mpv has been asked for and not reached yet. It seeks in the
    /// background and goes on reporting the old position meanwhile; taken
    /// as the playhead, those put the timeline back where it was until the
    /// seek landed, and the next swipe started from there. The Apple TV,
    /// after a jump to 81.3 s: "swipe 297 pt from 90.5s", a second later.
    @ObservationIgnored private var seekLanding: (target: Double, at: Date)?

    /// Whether a position mpv reports is the playhead, and not the one
    /// before a seek still in flight. A seek that never lands (a piece that
    /// never comes) stops holding positions back after 10 s.
    func acceptsPosition(_ position: Double) -> Bool {
        guard let landing = seekLanding else { return true }
        guard abs(position - landing.target) < 1.5 || Date().timeIntervalSince(landing.at) > 10 else { return false }
        seekLanding = nil
        return true
    }

    public func seek(to seconds: Double, showControls: Bool = true) {
        currentTime = max(seconds, 0)
        if duration > 0 {
            currentTime = min(currentTime, duration)
        }
        seekLanding = (currentTime, Date())
        // Into the middle of an opening or ending is the viewer choosing to
        // see it. Auto-skip took them on to its end instead, and only the
        // first time per file: on the TV, "i put a marker, and it just
        // places it like a minute infront of the marker ... but this is
        // only sometimes". Its very start is still skipped, which is where
        // "Start over" seeks to.
        if let chosen = skipWindows.first(where: { $0.contains(currentTime) && currentTime > $0.start + 1 }) {
            skippedWindowKeys.insert(Self.windowKey(chosen))
        }
        checkIntroStatus()
        if showControls { showControlsBriefly() }
        onSeek?(currentTime)
        #if os(macOS)
        cast.viewerSeeked(to: currentTime)
        #endif
        onPositionChange?(currentTime, duration)
    }

    public func seekRelative(by delta: Double, showControls: Bool = true) {
        seek(to: currentTime + delta, showControls: showControls)
        flashSeek(delta)
    }

    private func flashSeek(_ delta: Double) {
        seekFlashCount += 1
        seekFlash = SeekFlash(delta: delta, token: seekFlashCount)
        seekFlashTask?.cancel()
        seekFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            self?.seekFlash = nil
        }
    }

    public func toggleSmoothMotion() {
        isInterpolationEnabled.toggle()
        UserDefaults.standard.set(isInterpolationEnabled, forKey: "anicat_frame_interpolation")
        showControlsBriefly()
        flashHUD(isInterpolationEnabled ? "Smooth motion on" : "Smooth motion off", symbol: "film.stack")
    }

    public func toggleAnime4K() {
        isAnime4KEnabled.toggle()
        UserDefaults.standard.set(isAnime4KEnabled, forKey: "anicat_gpu_upscaling")
        showControlsBriefly()
        // Names Anime4K: the name says where it applies, so a film staying
        // as it was after "on" does not read as broken.
        flashHUD(isAnime4KEnabled ? "Upscaling: Anime4K" : "Upscaling: off", symbol: "4k.tv")
    }

    public func cycleAnime4K() {
        toggleAnime4K()
    }

    public func setVolume(_ newVolume: Double) {
        volume = min(max(newVolume, 0), 1)
        if volume > 0 { isMuted = false }
        onSetVolume?(volume)
        onSetMuted?(isMuted)
        showControlsBriefly()
    }

    public func toggleMute() {
        isMuted.toggle()
        onSetMuted?(isMuted)
        showControlsBriefly()
    }

    public func setPlaybackRate(_ rate: Double) {
        playbackRate = rate
        onSetSpeed?(rate)
        showControlsBriefly()
    }

    public func nextEpisode() {
        guard hasNextEpisode else { return }
        onNextEpisode?()
    }

    public func previousEpisode() {
        guard hasPreviousEpisode else { return }
        onPreviousEpisode?()
    }

    public func selectEpisode(_ number: Int) {
        guard number != episodeNumber else { return }
        onSelectEpisode?(number)
    }

    public func cycleSideways() {
        onCycleSideways?()
        showControlsBriefly()
    }

    /// What the Skip pill and its key press do: jump the window the pill is
    /// showing for, which during the two-second lead-in has not started yet.
    /// Landing on its end from before its start skips that lead-in too —
    /// that is what pressing Skip early asks for.
    public func skipPendingWindow() {
        guard let window = pendingSkipWindow ?? activeSkipWindow else { return }
        performSkip(window, flash: false)
    }

    private static func windowKey(_ window: SkipWindow) -> Int {
        Int((window.start * 10).rounded())
    }

    private func performSkip(_ window: SkipWindow, flash: Bool) {
        // Before the seek, never after: `seek` re-enters `checkIntroStatus`,
        // which would find `currentTime` still inside the window on a seek
        // mpv has not applied yet and skip it a second time.
        skippedWindowKeys.insert(Self.windowKey(window))
        PlayerLog.write(String(format: "[skip] auto-skipped %.0f-%.0fs from %.1fs", window.start, window.end, currentTime))
        if flash {
            flashSkip(window.flashLabel)
        }
        // An auto-skip leaves the chrome down: the label above says what
        // happened, and the controls coming up on their own read on the TV
        // as the player reacting to nothing.
        seek(to: window.end, showControls: !flash)
    }

    private func flashSkip(_ label: String) {
        skipFlashLabel = label
        skipFlashTask?.cancel()
        skipFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            self?.skipFlashLabel = nil
        }
    }

    /// mpv's chapter list for the file that just loaded. Called on every file
    /// load, with an empty list for a release that has no chapters, so the
    /// previous episode's windows cannot survive into this one.
    public func setChapters(_ chapters: [PlayerChapter], duration: Double?) {
        self.chapters = chapters.sorted { $0.time < $1.time }
        chapterWindows = PlayerChapters.skipWindows(chapters: self.chapters, duration: duration)
        skippedWindowKeys.removeAll()
        applySkipSources()
    }

    /// Called by `AniSkipClient`'s result for this episode. Resets the
    /// per-episode auto-skip guards so a freshly loaded episode's intro/outro
    /// can auto-skip again even though a previous episode already did.
    ///
    /// It no longer simply assigns the four fields: it is called with `nil`
    /// on every AniSkip miss, and chapters — which are the better source and
    /// usually arrive first — would have been wiped by that miss.
    /// Where the AniSkip half of the skip windows stands for this episode,
    /// in words, for the stream details panel. Nil for a title AniSkip does
    /// not cover (films, TV).
    public var aniSkipStatus: String?

    /// Windows found in the audio itself (`AppModel+SkipDetection`), per
    /// kind, the last resort after chapters and AniSkip.
    private var detectedIntro: (start: Double, end: Double)?
    private var detectedOutro: (start: Double, end: Double)?
    /// How audio detection stands for this episode, for the details panel.
    public var skipDetectionStatus: String?

    /// AniSkip's times, with each kind it has none for filled from detection.
    private var fallbackTimes: AniSkipClient.SkipTimes? {
        let introFromAniSkip = aniSkipTimes?.introStart != nil
        let outroFromAniSkip = aniSkipTimes?.outroStart != nil
        let intro = introFromAniSkip ? (aniSkipTimes?.introStart, aniSkipTimes?.introEnd) : (detectedIntro?.start, detectedIntro?.end)
        let outro = outroFromAniSkip ? (aniSkipTimes?.outroStart, aniSkipTimes?.outroEnd) : (detectedOutro?.start, detectedOutro?.end)
        guard intro.0 != nil || outro.0 != nil else { return nil }
        return AniSkipClient.SkipTimes(introStart: intro.0, introEnd: intro.1, outroStart: outro.0, outroEnd: outro.1)
    }

    public func setDetectedOpening(start: Double, end: Double) {
        detectedIntro = (start, end)
        applySkipSources()
    }

    public func setDetectedEnding(start: Double, end: Double) {
        detectedOutro = (start, end)
        applySkipSources()
    }

    /// Per episode, with the AniSkip reset in `resolveAndPlay`.
    public func clearDetectedSkips() {
        detectedIntro = nil
        detectedOutro = nil
        skipDetectionStatus = nil
        applySkipSources()
    }

    public func setAniSkipTimes(_ times: AniSkipClient.SkipTimes?) {
        aniSkipTimes = times
        skippedWindowKeys.removeAll()
        applySkipSources()
    }

    /// Recomputes the intro/outro pair from both sources. Chapters win per
    /// kind rather than wholesale: a release that chapters only its opening
    /// still takes its ending from AniSkip.
    private func applySkipSources() {
        let chapterWindows = trustedChapterWindows
        let chapterIntro = chapterWindows.first { $0.kind == .opening }
        let chapterOutro = chapterWindows.first { $0.kind == .ending }
        let fallback = fallbackTimes
        introStartTime = chapterIntro?.start ?? fallback?.introStart
        introEndTime = chapterIntro?.end ?? fallback?.introEnd
        outroStartTime = chapterOutro?.start ?? fallback?.outroStart
        outroEndTime = chapterOutro?.end ?? fallback?.outroEnd
        checkIntroStatus()
    }

    /// Whether the auto-skip setting should act the moment `currentTime`
    /// enters a skip window, rather than just surfacing the manual "Skip"
    /// button. A real stored property (mirrored to `UserDefaults`, same
    /// pattern as `autoPlayNextEnabled`) rather than a computed read of
    /// `UserDefaults` on every check — Settings' own toggle still writes the
    /// same key, but the player's own toggle button (there wasn't one before)
    /// needs something it can bind to and flip directly.
    /// Off by default on iPhone, on by default on the Mac.
    ///
    /// Not a whim: on a phone the intro is the one moment the viewer already
    /// has a thumb near the screen, and skipping it silently reads as the
    /// app having lost its place. On a desktop, where nobody is holding the
    /// machine, the silent skip is the point. Either default is overridden
    /// the moment `anicat_autoskip` exists.
    public var autoSkipEnabled: Bool = {
        #if os(iOS)
        return false
        #else
        return true
        #endif
    }() {
        didSet { UserDefaults.standard.set(autoSkipEnabled, forKey: "anicat_autoskip") }
    }

    public func toggleAutoSkip() {
        autoSkipEnabled.toggle()
        flashHUD(autoSkipEnabled ? "Auto-skip on" : "Auto-skip off", symbol: "forward.frame")
    }

    /// Despite the name (kept to avoid touching every call site), this walks
    /// every skip window — chapter-derived and AniSkip alike — against
    /// `currentTime`, and then gives the next-episode card its tick.
    public func checkIntroStatus() {
        // Nothing here can be trusted mid-resolve. `chapters` is still the
        // outgoing file's — only `MPV_EVENT_FILE_LOADED` replaces it — while
        // `currentTime` and `duration` are already the incoming episode's,
        // both written by `resolveAndPlay` before the load. Auto-skip on that
        // pair jumps a window this file does not have, and `loadFile` reads
        // the seeked `currentTime` straight back as `--start`: the episode
        // opens at a timestamp taken from the previous one's chapter list.
        // That is the failure `awaitingNewFile` exists to prevent, reached
        // through a door its own comment does not cover — the `duration`
        // didSet above, which fires one line after `currentTime` is set.
        guard !awaitingNewFile else {
            activeSkipWindow = nil
            pendingSkipWindow = nil
            isIntroActive = false
            isOutroActive = false
            return
        }

        let windows = skipWindows
        if autoSkipEnabled,
           let active = windows.first(where: { $0.contains(currentTime) }),
           !skippedWindowKeys.contains(Self.windowKey(active)) {
            // `performSkip` seeks, and `seek` re-enters this method with the
            // post-jump position; the rest of this pass would be working
            // from a `currentTime` that no longer exists.
            performSkip(active, flash: true)
            return
        }

        // Written only on a change. This runs on every time-pos event, one
        // per video frame, and `@Observable` announces every write, equal or
        // not: `PlayerView` reads these, so it was re-evaluated 24+ times a
        // second, and with the controls up that rebuilt both bars and every
        // button in them (`sample`, fullscreen, 2026-09-23: PlayerView.body
        // 422 samples with the controls up vs 256 hidden, PlayerBottomBar
        // 271; about 7 CPU points, 50.6-53.4% vs 44.7%).
        let active = windows.first { $0.contains(currentTime) }
        let pending = windows.first { $0.isPending(at: currentTime) }
        if activeSkipWindow != active { activeSkipWindow = active }
        if pendingSkipWindow != pending { pendingSkipWindow = pending }
        if isIntroActive != (active?.kind == .opening) { isIntroActive = active?.kind == .opening }
        if isOutroActive != (active?.kind == .ending) { isOutroActive = active?.kind == .ending }

        checkNextEpisodeCountdown()
    }

    /// Arms and ticks the next-episode card. The card only fronts the
    /// decision `AppModel` already makes — same setting, same "is there a
    /// next episode" — and adds a window in which the viewer can say no.
    private func checkNextEpisodeCountdown() {
        armNextEpisodeCountdown()
        // Arm first, expire second, in one pass. A window that ends at the
        // end of the file arms the countdown at a position nothing will ever
        // move past — there is no second tick to expire it in.
        //
        // Advanced on a copy and written back only if it moved: a mutating
        // call through the stored property is a write every tick, which
        // re-evaluated every view reading the countdown once per frame
        // (see `checkIntroStatus`).
        var countdown = nextEpisodeCountdown
        let expired = countdown.advance(to: currentTime, duration: duration)
        if countdown != nextEpisodeCountdown { nextEpisodeCountdown = countdown }
        if expired {
            print("[autonext] countdown expired at \(Int(currentTime))s of \(Int(duration))s, playing next")
            onNextEpisode?()
        }
    }

    private func armNextEpisodeCountdown() {
        guard nextEpisodeCountdown.phase == .idle,
              Self.isNextEpisodeCardEnabled,
              autoPlayNextEnabled,
              hasNextEpisode,
              !isMiniPlayerActive,
              !awaitingNewFile,
              duration > 0,
              // A stream whose tail the source cannot serve (pieces not yet
              // downloaded) makes mpv's load land on the
              // duration with nothing played. That read as "1431s of 1431s",
              // the card expired in the same pass, and Next chained through
              // three episodes in twelve seconds, none of them shown.
              secondsActuallyPlayed >= AppModel.minimumPlaybackBeforeCompletionSeconds else { return }
        // The card arms exactly `NextEpisodeCountdown.seconds` before the end
        // of the file, because that is where the countdown expires:
        // `advance` fires at `armedAt + seconds`, so wherever this arms is
        // where the next episode starts eight seconds later. Nothing in the
        // countdown was anchored to the end of the file, and every earlier
        // anchor therefore cut the episode short. Armed at the plain tail
        // (`duration - countdownTailSeconds`) it played the next episode 22
        // seconds early -- measured at 1400s of 1422s, in the middle of the
        // post-credits scene. Armed at the outro window under auto-skip it
        // was worse: the ending jump has already moved the position to the
        // window's end, so it armed there and cut everything after the
        // credits (46s in the same episode).
        //
        // A window that runs to the end of the file leaves no
        // position-seconds to count; `advance`'s end-of-file condition is
        // what expires the card there.
        guard currentTime >= duration - NextEpisodeCountdown.seconds else { return }
        nextEpisodeCountdown.arm(at: currentTime)
        print("[autonext] countdown armed at \(Int(currentTime))s of \(Int(duration))s (outro start \(outroStartTime.map { String(Int($0)) } ?? "none"))")
    }

    /// mpv reached the last frame (`eof-reached`). Gives the end-of-episode
    /// rules one tick at the file's end, because the position ticks may
    /// never have got there: see the observer in `MpvSurface`. Each rule
    /// keeps its own once-per-episode guard, so a tick they already acted
    /// on changes nothing.
    public func handleEndOfFile() {
        guard duration > 0, !isScrubbing else { return }
        // Judged by where mpv really got to, not `currentTime`: see
        // `playedTo`. With no tick at all the stream never played.
        let reached = playedFrom == nil ? 0 : playedTo
        if Self.isEarlyEnd(position: reached, duration: duration) {
            print("[autonext] eof-reached at \(Int(currentTime))s of \(Int(duration))s, mpv reached \(Int(reached))s: treated as a dead stream, not an end")
            reportPlaybackFailure("The stream stopped at \(Self.formatTimestamp(currentTime, padded: false)) of \(Self.formatTimestamp(duration, padded: false)).")
            return
        }
        let end = max(duration, currentTime)
        print("[autonext] eof-reached at \(Int(currentTime))s of \(Int(duration))s, countdown \(nextEpisodeCountdown.phase)")
        currentTime = end
        checkIntroStatus()
        onPositionChange?(end, duration)
    }

    /// Dismisses the card for this episode. Any key, a click outside it, or
    /// its own Cancel button.
    public func cancelNextEpisodeCountdown() {
        guard nextEpisodeCountdown.isVisible else { return }
        nextEpisodeCountdown.cancel()
    }

    public func playNextEpisodeNow() {
        guard nextEpisodeCountdown.playNow() else { return }
        onNextEpisode?()
    }

    /// No `@AppStorage` mirror on this object the way auto-skip and
    /// auto-play have: nothing here binds to it, it is read at the one
    /// moment the card would arm, and defaulting an absent key to on is the
    /// whole of its behaviour.
    static var isNextEpisodeCardEnabled: Bool {
        UserDefaults.standard.object(forKey: "anicat_next_up_card") as? Bool ?? true
    }

    public func showControlsBriefly() {
        if !areControlsVisible {
            areControlsVisible = true
        }
        #if os(macOS)
        NSCursor.setHiddenUntilMouseMoves(false)
        #endif
        autohideTask?.cancel()
        autohideTask = Task {
            // Longer on a phone: 2s is comfortable with a pointer already
            // on the controls, but a thumb has to travel, and the controls
            // vanishing mid-reach reads as the tap not having worked.
            //
            // 2s on the desktop, not the 3.5s this shipped with: a mouse
            // that has stopped moving over a playing picture is not reaching
            // for anything, and the chrome plus the dimming scrim sat over
            // the frame for a beat and a half after every seek and every
            // volume nudge. Moving the pointer brings it straight back, so
            // the cost of being too eager is one mouse twitch; the cost of
            // being too slow is chrome over the picture on every interaction.
            // The TV gets 3s: 2s is gone before the eye has found the
            // scrubber from across the room, and the phone's 5s read on a
            // real Apple TV as "the overlay stays for long".
            #if os(tvOS)
            try? await Task.sleep(nanoseconds: 3_000_000_000) // 3s
            #elseif os(iOS)
            try? await Task.sleep(nanoseconds: 5_000_000_000) // 5s
            #else
            try? await Task.sleep(nanoseconds: 2_000_000_000) // 2s
            #endif
            guard !Task.isCancelled, !isScrubbing, !isMenuOpen, !isPointerOverChrome, !isCasting else { return }
            await MainActor.run {
                // The chrome only goes while something is playing: a paused
                // player is usually paused *at* something, and hiding the
                // scrubber someone stopped to use is taking away the tool
                // they reached for.
                if self.isPlaying {
                    // Logged next to the nudges: a "blink" that follows this
                    // line by a frame is the chrome's geometry re-laying the
                    // video view out.
                    PlayerLog.write(String(format: "[chrome] auto-hidden at %.1fs", self.currentTime))
                    withAnimation(.smooth) {
                        self.areControlsVisible = false
                    }
                }
                // The pointer goes either way. A still frame is a picture
                // like any other, and an arrow parked in the middle of it is
                // the one piece of chrome that was never asked for. One
                // twitch brings it back.
                #if os(macOS)
                NSCursor.setHiddenUntilMouseMoves(true)
                #endif
            }
        }
    }

    public func cancelAutohide() {
        autohideTask?.cancel()
        autohideTask = nil
        areControlsVisible = true
        #if os(macOS)
        NSCursor.setHiddenUntilMouseMoves(false)
        #endif
    }

    public var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return currentTime / duration
    }

    public var formattedCurrentTime: String {
        formatTime(currentTime)
    }

    public var formattedDuration: String {
        formatTime(duration)
    }

    private func formatTime(_ seconds: Double) -> String {
        Self.formatTimestamp(seconds)
    }

    /// The one clock for every player and detail-page label. Without the
    /// hours field a 2 h film read "121:40" in the bottom bar and "Resume
    /// 95:12" on its page.
    /// `padded` keeps the player bar's fixed-width "04:05"; prose such as
    /// "Resume 4:05" reads it unpadded.
    public nonisolated static func formatTimestamp(_ seconds: Double, padded: Bool = true) -> String {
        let total = Int(max(seconds, 0))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: padded ? "%02d:%02d" : "%d:%02d", m, s)
    }

    public nonisolated static let playbackSpeeds: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    /// "1x", "1.25x", "0.5x". `%.2g` printed 1.25 as "1.2x".
    public nonisolated static func speedLabel(_ rate: Double) -> String {
        rate == rate.rounded() ? "\(Int(rate))x" : "\(rate)x"
    }
}

/// One track out of mpv's `track-list`, flattened to what the info
/// popover's pickers need. Here rather than in `MpvSurface` so the label
/// and the subtitle preference rule stay outside that file's AppKit and
/// libmpv island: both are pure, and neither can be exercised at all from
/// a test that has to bring up mpv first.
public struct PlayerTrack: Identifiable, Sendable, Hashable {
    /// mpv's own track id, in the string form `aid` and `sid` are set with.
    public let id: String
    public let lang: String?
    public let title: String?
    public let isSelected: Bool
    public let isForced: Bool

    /// The `sid` value that turns subtitles off. mpv spells it as a word,
    /// not an empty string.
    public static let off = "no"

    public init(id: String, lang: String?, title: String?, isSelected: Bool, isForced: Bool) {
        self.id = id
        self.lang = lang
        self.title = title
        self.isSelected = isSelected
        self.isForced = isForced
    }

    /// Whether a file's audio tracks leave out the language the Sub/Dub
    /// preference asks for: no English one under Dub, no Japanese one under
    /// Sub. The one rule `MpvSurface.selectAudioLanguage` already applies
    /// when it looks for the track to switch to, written here so the check
    /// after a file loads and the switch agree, and so it needs no mpv.
    ///
    /// Silent where it cannot judge: no audio tracks at all, or a single
    /// track with no language and no title, which is a release that never
    /// labelled it rather than one that lacks the language.
    public static func lacksWantedAudio(preferDub: Bool, audio: [PlayerTrack]) -> Bool {
        guard !audio.isEmpty else { return false }
        let has = audio.contains { track in
            preferDub ? track.isEnglishAudio : track.isJapaneseAudio
        }
        if has { return false }
        if audio.count == 1 {
            let lang = (audio[0].lang ?? "").lowercased()
            let title = (audio[0].title ?? "").trimmingCharacters(in: .whitespaces)
            if (lang.isEmpty || lang == "und") && title.isEmpty { return false }
        }
        return true
    }

    /// The test `lacksWantedAudio` and `MpvSurface.selectAudioLanguage` share:
    /// the language tag or the title names it, and under Dub a title that
    /// says "dub" counts as English.
    var isEnglishAudio: Bool { matches(["en", "eng", "english"], dubTitle: true) }
    var isJapaneseAudio: Bool { matches(["ja", "jp", "jpn", "japanese"], dubTitle: false) }

    /// Whole words of the title, not substrings: "en" sits inside "French"
    /// and "Commentary", and a substring match took a French track for the
    /// English dub.
    private func matches(_ wanted: [String], dubTitle: Bool) -> Bool {
        let lang = (lang ?? "").lowercased()
        let title = (title ?? "").lowercased()
        let words = title.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return wanted.contains(lang)
            || words.contains(where: wanted.contains)
            || (dubTitle && title.contains("dub"))
    }

    /// Whether the player menu needs its own Audio list beside the Sub / Dub
    /// row. A file with one Japanese and one English track is fully handled
    /// by Sub / Dub, so a second control for the same two choices only
    /// disagreed with it after a manual pick. The list stays when there is
    /// something Sub / Dub cannot name: two tracks in one language (a
    /// commentary, a 5.1 mix, two dubs) or a track that is neither.
    public static func needsAudioPicker(_ audio: [PlayerTrack]) -> Bool {
        guard audio.count > 1 else { return false }
        let english = audio.filter(\.isEnglishAudio).count
        let japanese = audio.filter(\.isJapaneseAudio).count
        return english > 1 || japanese > 1 || english + japanese < audio.count
    }

    /// "English", "English (Signs & Songs)", "Track 3".
    public var label: String {
        if id == Self.off { return "Off" }
        let name = lang.map(Self.languageName)
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = (trimmed?.isEmpty == false) ? trimmed : nil
        switch (name, detail) {
        case let (name?, detail?): return "\(name) (\(detail))"
        case let (name?, nil): return name
        case let (nil, detail?): return detail
        case (nil, nil): return "Track \(id)"
        }
    }

    /// Spells out the ISO 639 codes a release actually carries. Not
    /// `Locale.localizedString(forLanguageCode:)`: that answers in the
    /// viewer's own language, and the three-letter bibliographic codes
    /// Matroska files are tagged with ("ger", "chi", "dut") are not the
    /// ones it maps. An unlisted code is shown raw rather than guessed at.
    public static func languageName(_ code: String) -> String {
        let key = code.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return languageNames[key] ?? code
    }

    private static let languageNames: [String: String] = [
        "en": "English", "eng": "English", "english": "English",
        "ja": "Japanese", "jp": "Japanese", "jpn": "Japanese", "japanese": "Japanese",
        "es": "Spanish", "spa": "Spanish",
        "fr": "French", "fra": "French", "fre": "French",
        "de": "German", "deu": "German", "ger": "German",
        "it": "Italian", "ita": "Italian",
        "pt": "Portuguese", "por": "Portuguese",
        "ru": "Russian", "rus": "Russian",
        "zh": "Chinese", "zho": "Chinese", "chi": "Chinese",
        "ko": "Korean", "kor": "Korean",
        "ar": "Arabic", "ara": "Arabic",
        "nl": "Dutch", "nld": "Dutch", "dut": "Dutch",
        "pl": "Polish", "pol": "Polish",
        "sv": "Swedish", "swe": "Swedish",
        "no": "Norwegian", "nor": "Norwegian",
        "da": "Danish", "dan": "Danish",
        "fi": "Finnish", "fin": "Finnish",
        "tr": "Turkish", "tur": "Turkish",
        "th": "Thai", "tha": "Thai",
        "vi": "Vietnamese", "vie": "Vietnamese",
        "id": "Indonesian", "ind": "Indonesian",
        "ms": "Malay", "msa": "Malay", "may": "Malay",
        "hi": "Hindi", "hin": "Hindi",
        "he": "Hebrew", "heb": "Hebrew",
        "uk": "Ukrainian", "ukr": "Ukrainian",
        "cs": "Czech", "ces": "Czech", "cze": "Czech",
        "hu": "Hungarian", "hun": "Hungarian",
        "el": "Greek", "ell": "Greek", "gre": "Greek",
        "ro": "Romanian", "ron": "Romanian", "rum": "Romanian",
        "tl": "Filipino", "fil": "Filipino",
    ]

    private static let englishCodes: Set<String> = ["en", "eng", "english"]

    public var isEnglish: Bool {
        if let lang, Self.englishCodes.contains(lang.lowercased()) { return true }
        return title?.lowercased().contains("english") ?? false
    }

    /// A signs-and-songs track: the handful of lines a dub viewer still
    /// wants (on-screen text, opening lyrics) rather than a full
    /// translation. Release groups say so in the title as often as they set
    /// the forced flag, so both have to count.
    public var isSignsOnly: Bool {
        let name = title?.lowercased() ?? ""
        return isForced || name.contains("sign") || name.contains("song")
    }

    /// Which subtitle track a Sub/Dub toggle should land on, given what the
    /// file carries and whatever the viewer last picked by hand. `nil` means
    /// "leave `sid` where it is" — a release with nothing matching is not a
    /// reason to strip the subtitles already showing.
    ///
    /// mpv runs its own subtitle selection when a file is loaded, and
    /// nothing on the Sub/Dub path used to touch `sid` at all, so whatever
    /// that selection had settled on for one audio language stayed put when
    /// the audio changed under it: Sub after Dub kept the narrow signs
    /// track it had been left with.
    public static func preferredSubtitle(
        preferDub: Bool,
        tracks: [PlayerTrack],
        explicit: String?
    ) -> String? {
        // A pick made by hand outranks both rules, a deliberate Off
        // included, for as long as this file stays loaded.
        if let explicit, explicit == off || tracks.contains(where: { $0.id == explicit }) {
            return explicit
        }
        let english = tracks.filter(\.isEnglish)
        if preferDub {
            return (english.first(where: \.isSignsOnly) ?? tracks.first(where: \.isSignsOnly))?.id
        }
        // Some groups tag the full English track with the audio's language:
        // YURASUKA's Classroom of the Elite BD ships "Full Subtitles [MTBB]"
        // as jpn beside an eng "Signs/Songs", and Sub landed on the signs.
        let mislabeledFull = tracks.first { !$0.isSignsOnly && $0.isJapaneseAudio }
        return (english.first(where: { !$0.isSignsOnly }) ?? mislabeledFull ?? english.first)?.id
    }
}


/// A contiguous stretch of the timeline that is already available.
public struct BufferedSpan: Equatable, Sendable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    /// Sorted and coalesced; overlapping or touching spans become one, so
    /// the bar never draws two capsules butted against each other with a
    /// hairline of track showing between.
    public static func merged(_ spans: [BufferedSpan], closingGapsUnder gap: Double = 0) -> [BufferedSpan] {
        let sorted = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var out: [BufferedSpan] = []
        for span in sorted {
            if let last = out.last, span.start <= last.end + gap {
                out[out.count - 1].end = max(last.end, span.end)
            } else {
                out.append(span)
            }
        }
        return out
    }
}

/// One line of the player's stream details panel.
public struct StreamDetailRow: Identifiable, Sendable, Hashable {
    public let label: String
    public let value: String
    public var id: String { label }

    public init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}
