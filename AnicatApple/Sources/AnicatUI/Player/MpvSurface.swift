import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
#if os(tvOS)
import AVKit
import CoreMedia
#endif
import Libmpv

/// Carries a non-`Sendable` value across an explicit `@Sendable` closure
/// boundary. Safe here specifically because the receiving closure only ever
/// reads it once, after the sender has already stopped touching it — not a
/// general-purpose escape hatch.
private final class UnsafeSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Whether anything draws the ambient glow, and so whether the video is
/// sampled for it. Only the Mac's player does; the phone's has no glow, and
/// feeding one cost it a readable drawable and a copy per sample.
#if os(iOS)
private let ambientGlowAvailable = false
#else
private let ambientGlowAvailable = true
#endif

/// How mpv's frames reach the screen: mpv's own `gpu-next` output through
/// Vulkan, which MoltenVK maps onto Metal, drawing into a `CAMetalLayer` we
/// own and hand over as `wid`. That needs MPVKit's libmpv, whose `moltenvk`
/// context (their patch 0001) takes the layer pointer and creates a Vulkan
/// surface on it: no window, no view of mpv's own, no render context or
/// render thread of ours. Stock mpv has no such context; its macOS backend
/// only knows how to open its own window (tried 2026-09-06 with `macvk`:
/// "[vo/gpu-next] Window size: 1920x1080" and a fullscreen window nobody
/// asked for). The OpenGL render-API path that preceded it was removed after
/// 6.0.0 and 6.0.1 shipped without anyone needing it.
///
/// Verified on an M4 Pro, macOS 26: video, subtitles, Anime4K, two
/// open/close cycles, no window of mpv's own, zero libmpv frames on the
/// main thread under `sample`.
///
/// The layer mpv draws into.
///
/// The `drawableSize` override is MPVKit's workaround, carried over: during
/// a resize MoltenVK briefly forces the drawable to 1x1 to flush a
/// presentation, and if that value sticks the picture flickers or stays
/// 1x1. Refusing sizes that small keeps the last real one.
final class MpvMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }

    /// MoltenVK sets `framebufferOnly` to true when the swapchain is only
    /// ever a colour attachment, and a framebuffer-only texture cannot be
    /// sampled by the ambient glow's scale kernel. Pinned false; the cost
    /// is a texture the GPU cannot treat as write-only, which does not
    /// register at 1080p on a desktop GPU. Not on the phone, which has no
    /// glow to feed and pays for it in every presented frame.
    #if !os(iOS)
    override var framebufferOnly: Bool {
        get { false }
        set {}
    }
    #endif

    /// The ambient sampler. Every
    /// drawable handed to MoltenVK is registered so its presented handler
    /// can copy the finished picture.
    nonisolated(unsafe) var ambientSampler: AmbientMetalSampler?

    override func nextDrawable() -> CAMetalDrawable? {
        let drawable = super.nextDrawable()
        if let drawable, let ambientSampler {
            ambientSampler.track(drawable)
        }
        return drawable
    }
}

#if os(macOS)
/// The `.metal` child: a layer-hosting view whose layer is the
/// `MpvMetalLayer` mpv renders into. mpv's `moltenvk` context reads the
/// layer's `drawableSize` when it (re)configures and lets the swapchain
/// follow it afterwards, so this view's only job is to keep that size in
/// step with its bounds at the backing scale; there is nothing to draw.
@MainActor
public final class MpvMetalView: NSView {
    let metalLayer = MpvMetalLayer()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.contentsScale = 2
        // Layer-hosting (assign before wantsLayer), not layer-backed:
        // AppKit must not replace or manage this layer.
        layer = metalLayer
        wantsLayer = true
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    public override func layout() {
        super.layout()
        syncDrawableSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncDrawableSize()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncDrawableSize()
    }

    private var pendingDrawableSync: DispatchWorkItem?
    private var pendingDrawableReport: DispatchWorkItem?
    /// The size last handed to `onDrawableSizeChanged`; see the work item in
    /// `syncDrawableSize`.
    private var lastReportedDrawableSize: CGSize = .zero

    /// Fired after a settled resize has been applied to the layer. mpv's
    /// MoltenVK context reads the layer's size only when the video
    /// reconfigures, never on a plain resize, so after a window or
    /// fullscreen change libplacebo drew the old-sized picture into the
    /// top-left of the new-sized drawable and left the rest black. The
    /// coordinator answers this by forcing one reconfig.
    var onDrawableSizeChanged: ((CGSize) -> Void)?

    /// The layer's frame follows the bounds immediately (Core Animation
    /// scales the last drawable into it, so the picture never tears or
    /// gaps), but the drawable size, which is what makes MoltenVK rebuild
    /// the swapchain, is applied at most once per 50ms. SwiftUI animates
    /// the mini-player's frame change by re-laying this view out on every
    /// frame of the minimize spring; a swapchain rebuild per frame on top
    /// of decoding and rendering is what made the whole app hitch each time
    /// the player was minimized or restored.
    ///
    /// The 50ms is a *trailing* debounce, not a rate limit, which is why the
    /// spring's settling tail costs nothing extra: every layout pass cancels
    /// the pending work item, so exactly one rebuild happens 50ms after the
    /// frame stops moving, however long it took to get there.
    func syncDrawableSize() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.frame = bounds
        if DebugHooks.env("ANICAT_PLAYER_DEBUG") != nil || metalLayer.drawableSize != CGSize(width: bounds.width * scale, height: bounds.height * scale) {
            PlayerLog.write(String(format: "[metal] bounds %@ scale %.0f drawable %@ superview %@", NSStringFromRect(bounds), scale, NSStringFromSize(metalLayer.drawableSize), superview.map { NSStringFromRect($0.frame) } ?? "-"))
        }
        pendingDrawableSync?.cancel()
        let changingFullScreen = FullScreenState.shared.isTransitioning
        let target = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.metalLayer.drawableSize != target {
                self.metalLayer.drawableSize = target
            }
            // Against the last size reported, not the layer's own: while a
            // picture is playing MoltenVK rebuilds its swapchain and writes
            // `drawableSize` itself, so the layer already read `target` by the
            // time this ran and the report was skipped. A minimize while
            // playing logged the drawable stepping down to 639x359 with no
            // "[nudge] drawable now" at all and the size check still comparing
            // against 2500x1560; the mini-player showed the top-left of the
            // full picture, and a restore after a paused minimize stayed at
            // 320x180 in the corner. Only a paused resize, where nothing
            // renders, ever reached mpv.
            // Fullscreen applies the drawable on every layout pass (below), so
            // the report gets a trailing 50ms of its own there. Minimizing or
            // restoring the fullscreen player re-lays this view out about 70
            // times, and each report was a nudge; paused, each nudge is a
            // refresh seek. The player log of a paused restore ended with the
            // vo at 640x360 in a 3024x1898 layer and the size check out of
            // attempts; with this, one report each way, reconfigured in
            // 0.12s.
            self.pendingDrawableReport?.cancel()
            let report = DispatchWorkItem { [weak self] in
                guard let self, self.lastReportedDrawableSize != target else { return }
                self.lastReportedDrawableSize = target
                self.onDrawableSizeChanged?(target)
            }
            self.pendingDrawableReport = report
            if changingFullScreen && self.lastReportedDrawableSize.width > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: report)
            } else {
                report.perform()
            }
        }
        pendingDrawableSync = work
        // Debounce is only for the mini-player minimize spring, which
        // re-lays this view out every frame; a swapchain rebuild per frame
        // was the hitch. Fullscreen enter/exit is one step change, and the
        // debounce there let mpv configure at the stale windowed size in
        // the 50ms gap and keep it (the picture stuck in the top-left of a
        // fullscreen window, seen in the player log on a replay). So: apply
        // now on the first size, and whenever the window is or is becoming
        // fullscreen; debounce only a plain windowed resize.
        //
        // Immediate only while fullscreen is being entered or left, not for
        // as long as the window is fullscreen: minimizing to the mini-player
        // and back inside a fullscreen window re-laid this view out about 70
        // times, each applied, each a swapchain rebuild. Paused, whichever
        // rebuild came last was never drawn into -- the picture stayed at
        // 640x360 in the corner of a 3024x1898 layer, over black or magenta,
        // with mpv's own size check reading the right size. The spring
        // settles into one rebuild with a trailing 120ms; 50ms fired mid-
        // spring on a loaded main thread, whose layout steps came 30-40ms
        // apart.
        if metalLayer.drawableSize == .zero || metalLayer.drawableSize.width <= 1 || changingFullScreen {
            work.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }
    }
}

/// The view SwiftUI hosts. It owns pointer handling and reports its size to
/// the controller; an `MpvMetalView` child does the drawing. The iOS twin puts a UIKit
/// `CAMetalLayer` view in the same slot under the same coordinator.
///
/// Pointer events live on a transparent topmost subview rather than on the
/// render child, so a child that handles events itself (mpv's own view
/// subclass, in a backend that inserts one) cannot swallow the click.
@MainActor
public final class MpvHostView: NSView {
    public weak var coordinator: MpvSurface.Coordinator?
    public private(set) var metalView: MpvMetalView?
    private let eventCatcher = MpvEventCatcherView(frame: .zero)

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        let metal = MpvMetalView(frame: bounds)
        metal.autoresizingMask = [.width, .height]
        addSubview(metal)
        metalView = metal
        eventCatcher.frame = bounds
        eventCatcher.autoresizingMask = [.width, .height]
        addSubview(eventCatcher)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    public override var isFlipped: Bool { false }

    /// mpv adds its subview at the end; keep the catcher above it.
    public override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if subview !== eventCatcher, eventCatcher.superview === self {
            eventCatcher.removeFromSuperview()
            addSubview(eventCatcher)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        window?.acceptsMouseMovedEvents = true
        eventCatcher.coordinator = coordinator
        coordinator?.attachMpv(to: self)
        reportContainerSize()
    }

    public override func layout() {
        super.layout()
        reportContainerSize()
    }

    func reportContainerSize() {
        coordinator?.controller.videoContainerSize = bounds.size
    }

    /// Rounded corners for the mini-player, applied on this layer rather
    /// than through SwiftUI's `.clipShape`. A clip shape over a view whose
    /// layer changes every frame becomes a mask layer, and Core Animation
    /// then renders the 60fps video offscreen before masking it, every
    /// frame, for as long as the mini-player is up. `cornerRadius` with
    /// `masksToBounds` is handled during compositing.
    public func setCornerRadius(_ radius: CGFloat) {
        guard let layer, layer.cornerRadius != radius else { return }
        layer.cornerRadius = radius
        layer.masksToBounds = radius > 0
    }
}

/// Transparent, topmost, and the only thing that hears the pointer. See
/// `MpvHostView`.
@MainActor
final class MpvEventCatcherView: NSView {
    weak var coordinator: MpvSurface.Coordinator?
    private var trackingArea: NSTrackingArea?

    override var isOpaque: Bool { false }

    /// Every click toggles play/pause immediately, no waiting to see if a
    /// second click is coming — `clickCount` on this same event already
    /// tells us that. A double click also carries a fullscreen toggle, at
    /// the cost of two play/pause flips netting out to no state change
    /// (the same trade-off YouTube's own player makes) rather than making
    /// every single click wait ~300ms to find out whether it's a double.
    override func mouseDown(with event: NSEvent) {
        if coordinator?.controller.isDismissingMenu == true { return }
        coordinator?.controller.togglePlayPause()
        if event.clickCount >= 2 {
            if let window = AppWindow.main ?? NSApp.keyWindow {
                AppWindow.setToolbarVisible(false)
                FullScreenGuard.toggle(on: window)
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        coordinator?.controller.showControlsBriefly()
    }
}

#else

/// The iOS `.metal` child. UIKit has no layer-hosting concept, so the layer
/// is claimed through `layerClass` instead: the view's own backing layer
/// *is* the `MpvMetalLayer`, which is what keeps UIKit from swapping in a
/// plain `CALayer` the way an assigned one would be.
@MainActor
public final class MpvMetalView: UIView {
    public override class var layerClass: AnyClass { MpvMetalLayer.self }

    var metalLayer: MpvMetalLayer { layer as! MpvMetalLayer }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = .black
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        syncDrawableSize()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        syncDrawableSize()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        syncDrawableSize()
    }

    func syncDrawableSize() {
        // `UIScreen.main` only as a fallback: it is the wrong screen on an
        // external display and deprecated besides, but a view that has not
        // reached a window yet has no screen of its own to ask.
        let scale = window?.screen.scale ?? UIScreen.main.scale
        metalLayer.contentsScale = scale
        metalLayer.frame = bounds
        let target = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard metalLayer.drawableSize != target else { return }
        metalLayer.drawableSize = target
        onDrawableSizeChanged?(target)
    }

    /// Same contract as the macOS twin: the coordinator forces a vo
    /// reconfig so mpv's MoltenVK context re-reads the drawable size.
    var onDrawableSizeChanged: ((CGSize) -> Void)?
}

/// The iOS twin of `MpvHostView`, same contract: it owns touch handling and
/// reports its size to the controller, and the `MpvMetalView` under it does
/// the drawing for the one backend iOS has.
@MainActor
public final class MpvHostView: UIView {
    public weak var coordinator: MpvSurface.Coordinator?
    public private(set) var metalView: MpvMetalView?
    private let eventCatcher = MpvEventCatcherView(frame: .zero)

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = .black
        let metal = MpvMetalView(frame: bounds)
        metal.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(metal)
        metalView = metal
        eventCatcher.frame = bounds
        eventCatcher.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(eventCatcher)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// mpv adds its subview at the end; keep the catcher above it.
    public override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        if subview !== eventCatcher, eventCatcher.superview === self {
            bringSubviewToFront(eventCatcher)
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        eventCatcher.coordinator = coordinator
        // Before `attachMpv`, not after: UIKit runs `didMoveToWindow` ahead
        // of the first `layoutSubviews`, so mpv's moltenvk context would
        // otherwise configure its swapchain against the layer's default
        // drawable size rather than the one this view is about to have.
        metalView?.syncDrawableSize()
        coordinator?.attachMpv(to: self)
        reportContainerSize()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        reportContainerSize()
    }

    func reportContainerSize() {
        coordinator?.controller.videoContainerSize = bounds.size
    }

    /// Same contract as the macOS host: see its `setCornerRadius`.
    public func setCornerRadius(_ radius: CGFloat) {
        guard layer.cornerRadius != radius else { return }
        layer.cornerRadius = radius
        layer.masksToBounds = radius > 0
    }
}

/// Transparent, topmost, and the only thing that hears the touch. See
/// `MpvHostView`.
@MainActor
final class MpvEventCatcherView: UIView {
    weak var coordinator: MpvSurface.Coordinator?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.numberOfTapsRequired = 1
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// One recognizer, deliberately: there is no fullscreen to toggle on
    /// iOS, so a second double-tap recognizer would buy nothing and cost
    /// every single tap the double-tap timeout before it could fire. A
    /// double tap therefore flips play/pause twice and nets out, the same
    /// trade-off the macOS catcher's `clickCount` comment records.
    @objc private func handleTap() {
        coordinator?.controller.togglePlayPause()
    }
}
#endif

public struct MpvSurface {
    @Bindable public var controller: PlayerController
    public let streamURL: URL?
    /// See `MpvHostView.setCornerRadius`.
    public let cornerRadius: CGFloat

    public init(controller: PlayerController, streamURL: URL?, cornerRadius: CGFloat = 0) {
        self.controller = controller
        self.streamURL = streamURL
        self.cornerRadius = cornerRadius
    }

    /// The body of `makeNSView`/`makeUIView`. Shared so the two
    /// representable conformances below are nothing but their required
    /// spellings — everything they actually do is the same.
    @MainActor
    fileprivate func makeHostView(coordinator: Coordinator) -> MpvHostView {
        let view = MpvHostView(frame: .zero)
        view.coordinator = coordinator
        coordinator.hostView = view
        coordinator.controller = controller

        if let streamURL {
            coordinator.setPendingStreamURL(streamURL.absoluteString)
        }

        return view
    }

    /// The body of `updateNSView`/`updateUIView`.
    @MainActor
    fileprivate func updateHostView(_ view: MpvHostView, coordinator: Coordinator) {
        view.coordinator = coordinator
        coordinator.hostView = view
        view.setCornerRadius(cornerRadius)
        coordinator.controller = controller

        if view.window != nil && coordinator.mpvHandle == nil {
            coordinator.attachMpv(to: view)
        }

        if let streamURL {
            coordinator.loadFile(url: streamURL.absoluteString)
        } else {
            coordinator.clearLoadedURL()
        }

        coordinator.setPaused(!controller.isPlaying)
        coordinator.applyAnime4K(enabled: controller.isAnime4KEnabled)
        coordinator.applyInterpolation(enabled: controller.isSmoothMotionActive)
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    public final class Coordinator: NSObject, @unchecked Sendable {
        private var mpv: OpaquePointer?
        /// Held by every caller that reads `mpv` off the main thread, and by
        /// `stop()` while it takes the handle away. `stop()` only waits for
        /// the event loop before `mpv_destroy`; a track walk on a global
        /// queue that had already passed its `guard let mpv` kept using the
        /// freed core.
        private let handleLock = NSLock()

        /// Runs `body` with the handle pinned, or returns nil once `stop()`
        /// has taken it. Not for the main thread or the event loop, which
        /// are ordered against `stop()` already; nesting it deadlocks.
        private func withHandle<T>(_ body: (OpaquePointer) -> T) -> T? {
            handleLock.lock()
            defer { handleLock.unlock() }
            guard let mpv else { return nil }
            return body(mpv)
        }
        /// Guards the fields the event-loop thread and the main thread both
        /// write: `isRunning`, `lastDrawableSize`, `reconfigAttemptsForSize`
        /// and `lastSizeCheckAt`. `fullScreenTransitionEnded` runs the forced
        /// size check on main while the loop runs its idle one, and a plain
        /// `CGSize` read during the other thread's write can come back half
        /// old, half new. A leaf: never held across an mpv call or while
        /// taking `handleLock`/`nudgeLock`, because `verifyVideoSizeIfDue`
        /// calls into a nudge that reads `lastDrawableSize` itself.
        private let crossThreadLock = NSLock()
        private var _isRunning = false
        private var isRunning: Bool {
            get { crossThreadLock.withLock { _isRunning } }
            set { crossThreadLock.withLock { _isRunning = newValue } }
        }
        fileprivate var controller: PlayerController
        fileprivate weak var hostView: MpvHostView?
        private var lastLoadedURL: String?
        private var pendingStreamURL: String?
        private var lastAnime4KState: Bool?
        private var lastInterpolationState: Bool?
        /// mpv's pause state as last written or last reported, so
        /// `setPaused` can skip a write that changes nothing. `updateHostView`
        /// calls it on every SwiftUI update of the player, and on the Mac the
        /// write is a synchronous `mpv_set_property` on the main thread that
        /// waits for the core. The `pause` observer keeps it in step with
        /// changes that did not come through here (mpv pausing itself at the
        /// end under `keep-open`): a cache of writes alone would read
        /// "already playing" there and swallow the viewer's play press.
        private var lastPausedWritten: Bool?
        /// HDR or above 1080p: the filter's 8-bit 4:2:0 input would flatten HDR, and
        /// nothing anime ships above 1080p. Read from the decoder's own params.
        private var smoothBlockedByContent = false
        #if os(tvOS)
        /// The window whose display mode was asked to match the file, kept
        /// so `stop` can hand the mode back after the view is gone.
        private weak var displayMatchedWindow: UIWindow?
        private var lastDisplayRequest: String?
        #endif
        private var sidewaysSavedHwdec: String?
        /// The `sid` the viewer picked from the subtitle list, so a later
        /// Sub/Dub toggle re-applies it rather than running the language
        /// rule over the top of it. Scoped to one file: track ids mean
        /// nothing across releases, so `loadFile` clears it.
        private var explicitSubtitleTrackId: String?
        /// Whether this file has already had the title's remembered tracks
        /// put back. `MPV_EVENT_FILE_LOADED` is not the only event that can
        /// arrive for one file, and re-applying would undo a pick the viewer
        /// made after the load.
        private var didApplyTrackMemory = false
        // Signaled once by the event-loop task's own thread when it has
        // actually stopped touching `mpv`, so `stop()` can block until that
        // happens before it frees the render context or destroys the
        // handle. Waiting on `isRunning` alone was not enough — the flag
        // flipping false and the loop noticing it are two different threads
        // observing the same field with no ordering between them and
        // whoever's `mpv`/render-context call landed first.
        private let eventLoopStopped = DispatchSemaphore(value: 0)

        public var mpvHandle: OpaquePointer? { mpv }

        init(controller: PlayerController) {
            self.controller = controller
            super.init()
        }

        deinit {
            // `dismantleNSView` stops the coordinator on the main thread
            // before releasing it; this only catches one dropped without it.
            guard isRunning else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { stop() }
            } else {
                assertionFailure("MpvSurface.Coordinator released off the main thread while running")
            }
        }

        func setPendingStreamURL(_ url: String) {
            pendingStreamURL = url
        }

        @MainActor
        func attachMpv(to view: MpvHostView) {
            guard mpv == nil else { return }
            setupMpv(for: view, controller: controller)
        }

        @MainActor
        func setupMpv(for view: MpvHostView, controller: PlayerController) {
            guard mpv == nil else { return }

            guard let handle = mpv_create() else {
                print("[libmpv] Failed to create mpv instance")
                return
            }

            do {
                // See `MpvMetalLayer`. `wid` is the CAMetalLayer pointer;
                // MPVKit's moltenvk context bridges it back and creates the
                // Vulkan surface on it. All of this must precede
                // mpv_initialize, after which the vo already exists.
                // The layer is not Sendable, so only its address leaves
                // the main-actor block; that address is all mpv wants.
                let layerAddress: Int64? = MainActor.assumeIsolated {
                    view.metalView.map { Int64(Int(bitPattern: Unmanaged.passUnretained($0.metalLayer).toOpaque())) }
                }
                guard var wid = layerAddress else {
                    print("[libmpv] metal backend without a metal layer")
                    mpv_destroy(handle)
                    return
                }
                MainActor.assumeIsolated {
                    // Seeded from the layer as it is now: the first size was
                    // applied before this closure existed, and a check that
                    // knows no size checks nothing.
                    self.lastDrawableSize = view.metalView?.metalLayer.drawableSize ?? .zero
                    PlayerLog.write(String(format: "[libmpv] surface attached, layer %.0fx%.0f", self.lastDrawableSize.width, self.lastDrawableSize.height))
                    view.metalView?.onDrawableSizeChanged = { [weak self] size in
                        self?.drawableSizeChanged(to: size)
                    }
                    #if os(macOS)
                    self.fullScreenObserver = NotificationCenter.default.addObserver(
                        forName: FullScreenGuard.transitionEndedNotification, object: nil, queue: .main
                    ) { [weak self, weak view] _ in
                        guard let self, let view else { return }
                        MainActor.assumeIsolated { self.fullScreenTransitionEnded(view: view) }
                    }
                    #endif
                    #if os(tvOS)
                    // Not didBecomeActive: that also fires after Control
                    // Center or Siri, and re-asking the mode already set cost
                    // 15 dropped frames and a freeze (see `matchDisplay`).
                    self.resumeObserver = NotificationCenter.default.addObserver(
                        forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
                    ) { [weak self, weak view] _ in
                        guard let self else { return }
                        MainActor.assumeIsolated { self.redisplayAfterResume(view: view) }
                    }
                    // The TV goes black for seconds while it locks onto the
                    // mode `matchDisplay` asked for, and the owner heard the
                    // episode start over a black screen ("the tv goes black
                    // when starting a stream but the audio does already
                    // play"). Playback waits out the switch.
                    self.modeSwitchObservers = [
                        NotificationCenter.default.addObserver(
                            forName: .AVDisplayManagerModeSwitchStart, object: nil, queue: .main
                        ) { [weak self] _ in
                            MainActor.assumeIsolated { self?.holdForModeSwitch() }
                        },
                        NotificationCenter.default.addObserver(
                            forName: .AVDisplayManagerModeSwitchEnd, object: nil, queue: .main
                        ) { [weak self] _ in
                            MainActor.assumeIsolated { self?.releaseModeSwitchHold(reason: "switch ended") }
                        },
                    ]
                    #endif
                    if ambientGlowAvailable,
                       let layer = view.metalView?.metalLayer,
                       let device = layer.device ?? MTLCreateSystemDefaultDevice(),
                       let sampler = AmbientMetalSampler(device: device) {
                        sampler.videoAspect = { [weak self] in self?.controller.videoAspectRatio }
                        sampler.playbackPosition = { [weak self] in self?.controller.currentTime ?? -1 }
                        sampler.onThumbnail = { [weak self] image, inset in
                            guard let self else { return }
                            // Sideways for the same reason the view drops the
                            // glow there: the picture is rotated inside the
                            // window, so an edge of the frame is no longer the
                            // edge of the window it would be painted into.
                            // Gated here as well so the sampled frames are not
                            // handed over to be thrown away.
                            guard UserDefaults.standard.object(forKey: "anicat_ambient_glow") as? Bool ?? true,
                                  self.controller.sidewaysState == 0,
                                  !self.controller.awaitingNewFile else { return }
                            self.controller.setAmbientFrame(image, inset: inset)
                        }
                        layer.ambientSampler = sampler
                        self.usesMetalAmbientSampler = true
                        // Which of the two sampling paths this machine ended
                        // up on, in the log rather than behind a debug env
                        // var: the fallback's own symptom (a glow that lags
                        // or freezes) is the same shape as several other
                        // reports, and nothing in a sent-in log said which
                        // path was running.
                        PlayerLog.write("[glow] sampling the presented drawable")
                    } else {
                        PlayerLog.write("[glow] no Metal sampler; falling back to screenshot-raw")
                    }
                }
                mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
                mpv_set_option_string(handle, "vo", "gpu-next")
                mpv_set_option_string(handle, "gpu-api", "vulkan")
                #if os(tvOS)
                // Lets an HDR file reach the screen as HDR (the swapchain
                // takes the file's colourspace when the display accepts it)
                // instead of being tone-mapped to SDR. SDR files are drawn as
                // before. `matchDisplay` asks the TV for the matching mode.
                mpv_set_option_string(handle, "target-colorspace-hint", "yes")
                #endif
                mpv_set_option_string(handle, "gpu-context", "moltenvk")
                // None of mpv's own input: the event catcher hears the
                // pointer and the app owns the keyboard.
                mpv_set_option_string(handle, "input-cursor", "no")
                mpv_set_option_string(handle, "input-vo-keyboard", "no")
                mpv_set_option_string(handle, "input-media-keys", "no")
                // mpv's own warnings to stderr: a vo that fails to come up
                // says why there and nowhere else, and libmpv is silent by
                // default.
                mpv_set_option_string(handle, "terminal", "yes")
                mpv_set_option_string(handle, "msg-level", "all=warn")
            }
            mpv_set_option_string(handle, "keep-open", "yes")

            // High-performance Apple Silicon settings.
            // "Hardware Decoding" in Settings was decorative until this read
            // it back — re-wire on every mpv rewrite that touches this line.
            let hwdecEnabled = UserDefaults.standard.object(forKey: "anicat_hardware_decoding") == nil
                || UserDefaults.standard.bool(forKey: "anicat_hardware_decoding")
            mpv_set_option_string(handle, "hwdec", hwdecEnabled ? "videotoolbox" : "no")
            mpv_set_option_string(handle, "osc", "no")
            mpv_set_option_string(handle, "osd-level", "0")
            mpv_set_option_string(handle, "input-default-bindings", "no")
            mpv_set_option_string(handle, "demuxer-max-bytes", "128M")
            mpv_set_option_string(handle, "demuxer-readahead-secs", "15")
            mpv_set_option_string(handle, "demuxer-seekable-cache", "yes")
            mpv_set_option_string(handle, "cache", "yes")
            mpv_set_option_string(handle, "cache-pause", "yes")
            mpv_set_option_string(handle, "force-seekable", "yes")
            mpv_set_option_string(handle, "hr-seek", "default")
            mpv_set_option_string(handle, "ytdl", "no")
            mpv_set_option_string(handle, "sub-auto", "fuzzy")
            mpv_set_option_string(handle, "slang", "en,eng,English")
            // Pinned rather than inherited from whatever this build of mpv
            // defaults to: the other settings of this option make mpv drop
            // to a forced/signs track, or to none at all, once the audio it
            // picks is English too, which is exactly the file a dub release
            // opens as. `applySubtitlePreference` is then the only thing
            // narrowing subtitles, and only when Dub was actually asked for.
            mpv_set_option_string(handle, "subs-with-matching-audio", "yes")
            // A dual-audio release carries both tracks and mpv defaults to
            // the file's own flagged one (Japanese, on every release that
            // has one), so "Dubbed" played in Japanese no matter what the
            // resolve picked. `alang` is read at file load, which is why the
            // mid-episode switch goes through `selectAudioLanguage` instead.
            mpv_set_option_string(handle, "alang", Self.audioLanguages(preferDub: Self.preferDubSetting()))
            mpv_set_option_string(handle, "subs-fallback", "yes")
            #if os(macOS)
            // macOS 27 answers mpv 0.41's kAudioOutputUnitProperty_ChannelMap
            // with -50 when the unit was given a planar format, and FFmpeg
            // decodes AAC to planar float, so ao_coreaudio's init failed on
            // nearly every file ("requested format: ... floatp", then "unable
            // to set the input channel layout"). mpv fell back to
            // avfoundation, and the failed init left its CoreAudio hotplug
            // listener registered on the ao it had just freed: the next
            // device change ran hotplug_cb on freed memory, SIGSEGV in
            // mp_msg_va off a HAL listener queue, four reports 2026-09-16.
            // Interleaved float makes the init succeed, so there is no
            // fallback and no dangling listener. Forcing `ao=avfoundation`
            // was tried first and stopped the crash, but that output takes
            // seconds to follow AirPods going in or out (it froze outright
            // without an `ao-reload` of our own); coreaudio follows the
            // default device within ~40ms, measured in the same session.
            // Stereo is forced because mono was recorded drawing the same -50
            // (2026-09-16 notes; not re-measured), and one mono file falling
            // back is the crash again. Upstream:
            // mpv#18384 (the -50) and mpv#18382 (the listener); drop this
            // once MPVKit ships an mpv with both.
            if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
                mpv_set_option_string(handle, "audio-format", "float")
                mpv_set_option_string(handle, "audio-channels", "stereo")
            }
            #endif
            #if os(tvOS)
            // mpv's audiounit output sets the session up to mix with other
            // apps unless told it is exclusive, and an app that mixes is not
            // the Now Playing one: AirPods' buttons and taking one out reach
            // nothing ("i cant pause it or play it with my airpods").
            mpv_set_option_string(handle, "audio-exclusive", "yes")
            #endif

            let initStatus = mpv_initialize(handle)
            if initStatus < 0 {
                print("[libmpv] Failed to initialize mpv: \(initStatus)")
                mpv_destroy(handle)
                return
            }


            self.mpv = handle
            self.isRunning = true
            // Verbose, filtered to the `ao` prefixes in the event loop. At
            // `all=warn` the log showed that coreaudio's init failed and
            // nothing about why: the "requested format: ... floatp" line that
            // named the cause is a verbose one.
            mpv_request_log_messages(handle, "v")

            controller.onSeek = { [weak self] seconds in
                self?.seek(to: seconds)
            }
            controller.onSetPause = { [weak self] paused in
                #if os(tvOS)
                self?.heldForModeSwitch = false
                #endif
                self?.setPaused(paused)
            }
            controller.onSelectAudioLanguage = { [weak self] preferDub, completion in
                // Off the main thread: `selectAudioLanguage` walks
                // `track-list/N/...` with blocking property reads.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let switched = self.flatMap { s in s.withHandle { _ in s.selectAudioLanguage(preferDub: preferDub) } } ?? false
                    Task { @MainActor in completion(switched) }
                }
            }
            controller.onFetchTracks = { [weak self] completion in
                // Same reason as above, more so: this reads five
                // sub-properties per track over the whole list.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let tracks = self.flatMap { s in s.withHandle { _ in s.trackList() } } ?? (audio: [], subtitle: [])
                    Task { @MainActor in completion(tracks.audio, tracks.subtitle) }
                }
            }
            controller.onFetchMpvDetails = { [weak self] completion in
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let rows = self.flatMap { s in s.withHandle { _ in s.streamDetailRows() } } ?? []
                    Task { @MainActor in completion(rows) }
                }
            }
            controller.onFetchSmoothFrame = { [weak self] completion in
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let tag = self.flatMap { s in s.withHandle { h -> String? in
                        guard let c = mpv_get_property_string(h, "vf-metadata/smooth/lavfi.smooth_vt.frame") else { return nil }
                        defer { mpv_free(c) }
                        return String(cString: c)
                    } } ?? nil
                    Task { @MainActor in completion(tag) }
                }
            }
            controller.onSelectAudioTrack = { [weak self] id in
                self?.selectAudioTrack(id: id)
            }
            controller.onSelectSubtitleTrack = { [weak self] id in
                self?.selectSubtitleTrack(id: id)
            }
            controller.onSetVolume = { [weak self] volume in
                self?.setVolume(volume)
            }
            controller.onSetMuted = { [weak self] muted in
                self?.setMuted(muted)
            }
            controller.onSetSpeed = { [weak self] rate in
                self?.setSpeed(rate)
            }
            controller.onAudioFilterChanged = { [weak self] in
                guard let mpv = self?.mpv else { return }
                let filter = Coordinator.audioFilter()
                let status = mpv_set_property_string(mpv, "af", filter)
                PlayerLog.write("[audio] af set to \(filter.isEmpty ? "none" : filter): \(status)")
            }
            controller.onSetVideoEnabled = { [weak self] enabled in
                self?.setVideoEnabled(enabled)
            }
            controller.onReadProperty = { [weak self] name in
                self.flatMap { s in s.withHandle { _ in s.stringProperty(name) } } ?? nil
            }
            controller.onSetSubtitleScale = { [weak self] scale in
                self?.setSubtitleScale(scale)
            }
            controller.onSetSubtitleStyle = { [weak self] style in
                self?.setSubtitleStyle(style)
            }
            controller.onCycleSideways = { [weak self] in
                self?.cycleSideways()
            }
            controller.onSetFillScreen = { [weak self] fill, crop in
                self?.setFillScreen(fill, crop: crop)
            }
            controller.onSetPanscan = { [weak self] amount in
                self?.setPanscan(amount)
            }
            controller.onLiftSubtitles = { [weak self] share in
                self?.setSubtitleLift(share)
            }

            // `alang` matches the language tag only, so a track named
            // "Japanese FLAC 2.0" with no tag lost to the tagged English one
            // and Sub played the dub (AM11's Kono Oto Tomare). Picked here,
            // before mpv selects tracks: the same `aid` written after
            // FILE_LOADED made mpv seek back to the start behind a read-ahead
            // stuck on an undownloaded piece, and the picture sat black 45 s.
            mpv_hook_add(handle, 0, "on_preloaded", 0)
            mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
            mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
            // A seek into bytes not downloaded yet waits in `seeking`, never
            // in `paused-for-cache`: Kono Oto Tomare sat frozen at 17:15 for
            // 30 s with no spinner while a 16 MB piece came in.
            mpv_observe_property(handle, 14, "seeking", MPV_FORMAT_FLAG)
            mpv_observe_property(handle, 5, "cache-buffering-state", MPV_FORMAT_INT64)
            // NONE: a notification only. The ranges are read back as
            // sub-properties, the way the track list is, rather than by
            // walking the MPV_FORMAT_NODE map.
            mpv_observe_property(handle, 10, "demuxer-cache-state", MPV_FORMAT_NONE)
            // The end of the file as mpv sees it, not as `duration` says.
            // Every end-of-episode rule keys on `duration - time-pos`, and
            // `duration` is not always the file's: a reopened episode asked
            // AniSkip with 1407s for a 1380s file (anicat.log, 2026-09-11),
            // and against 1407 the last tick sits 27s short of every mark,
            // so neither the card nor auto-next ever fired. With keep-open
            // this goes true on the last frame. It never fires on a torrent
            // whose tail is not downloaded, so it is a backstop
            // for the position rules, not a replacement.
            mpv_observe_property(handle, 11, "eof-reached", MPV_FORMAT_FLAG)
            // The ASS header of whichever subtitle track is showing, so a
            // style's sizes can be put into that file's own units: changes
            // with every file and every track switch.
            mpv_observe_property(handle, 12, "sub-ass-extradata", MPV_FORMAT_NONE)
            // Which decoder mpv actually settled on, into the log: whether a
            // file plays on VideoToolbox or falls back to software decoding
            // is invisible otherwise, and a software fallback costs about 20
            // CPU points for as long as the file plays. Fires once per file
            // once the decoder is up, and again if mpv switches.
            mpv_observe_property(handle, 13, "hwdec-current", MPV_FORMAT_NONE)
            // Displayed size — what the overlay chrome needs to know where
            // the letterboxed video rect actually sits, as opposed to the
            // window's own size.
            //
            // `video-out-params`, not `video-params`: the latter is the
            // decoder's output, before the filter chain. Sideways mode
            // rotates the picture with a `vf` transpose, so under
            // `video-params` a 16:9 file still reported 16:9 while a 9:16
            // picture was on screen -- the chrome laid its bars out across
            // the middle of the turned picture and called the tall black
            // margins beside it part of the frame.
            mpv_observe_property(handle, 6, "video-out-params/dw", MPV_FORMAT_INT64)
            mpv_observe_property(handle, 7, "video-out-params/dh", MPV_FORMAT_INT64)
            mpv_observe_property(handle, 8, "video-params/dw", MPV_FORMAT_INT64)
            mpv_observe_property(handle, 9, "video-params/dh", MPV_FORMAT_INT64)

            startEventLoop()
            startFrameStatsLog()

            applyAnime4K(enabled: controller.isAnime4KEnabled)
            applyInterpolation(enabled: controller.isSmoothMotionActive)
            if controller.zoomAmount > 0 { setPanscan(controller.zoomAmount) }
            setPaused(!controller.isPlaying)
            setVolume(controller.volume)
            setMuted(controller.isMuted)
            setSpeed(controller.playbackRate)
            setSubtitleScale(PlayerController.subtitleScaleSetting)
            setSubtitleStyle(SubtitleStyle.current)
            if controller.isFillingScreen {
                setFillScreen(true, crop: controller.fillCrop)
            }

            if let pending = pendingStreamURL {
                loadFile(url: pending)
            }
        }

        /// Makes the vo reconfigure so the MoltenVK context re-reads the
        /// layer's drawable size (see `MpvMetalView.onDrawableSizeChanged`).
        ///
        /// mpv reconfigures the vo only when the output image parameters
        /// change, and only when a frame next passes through the filter
        /// chain. The first version of this set the aspect override to a
        /// detour and straight back, two commands in one frame interval,
        /// and mpv, seeing the same parameters at the next frame, did
        /// nothing at all: the player log shows three "forcing a reconfig"
        /// lines in a row with the vo still at the windowed size, and the
        /// picture at 72% in the top-left of the window. So the detour is
        /// held until the vo has actually reconfigured (or 250 ms, whichever
        /// is first) and then the original is restored, which is a second
        /// reconfig at the same drawable size.
        ///
        /// The detour is the picture's own aspect widened by one part in two
        /// thousand: a different rational for mpv, one pixel across a 1920
        /// wide picture for the eye. The 1.0 / 1.5 detour it replaces was a
        /// visible squeeze for however long it lasted.
        /// Returns whether a detour went out now; false when there is no
        /// handle or the nudge was deferred behind one still held.
        @discardableResult
        /// `reason` names the caller in the log line. A nudge is the one
        /// thing in the player that makes mpv reconfigure the output
        /// mid-stream, and a reconfig is a one-frame black; the owner
        /// reported the picture "blinking" mid-episode and the log had no
        /// line for the nudges the layout path sends, so it could not say
        /// whether they were the cause. Rare enough to log always.
        func nudgeVideoReconfig(reason: String = "size check") -> Bool {
            let debug = DebugHooks.env("ANICAT_PLAYER_DEBUG") != nil
            guard mpv != nil else {
                if debug { PlayerLog.write("[nudge] skipped: no handle") }
                return false
            }
            nudgeLock.lock()
            defer { nudgeLock.unlock() }
            guard restoreAspectOverride == nil else {
                // Deferred, not dropped: `scheduleNudgeRestore` runs it once
                // the pending detour is back. The mini-player restore that
                // left the picture at 320x180 in the top-left of the full
                // player logged the drawable applied about thirty times in
                // 600ms (640x360 up to 2521x1574 and back down to 2501x1561,
                // a step every 30-40ms on a loaded main thread), so most of
                // the size changes landed inside another nudge's window, and
                // the ones that did were skipped.
                nudgeRequestedWhilePending = true
                if debug { PlayerLog.write("[nudge] deferred: restore pending") }
                return false
            }
            let current = stringProperty("video-aspect-override") ?? "-1"
            // Written as steps: the one-expression version of this chain
            // took the CI toolchain past its type-check budget.
            var aspect: Double = 16.0 / 9.0
            if let reported = stringProperty("video-params/aspect").flatMap(Double.init), reported > 0 {
                aspect = reported
            } else if let overridden = Double(current), overridden > 0 {
                aspect = overridden
            }
            // Away from whatever is set now, and never restored to a detour.
            // The player log had `video-aspect-override` parked at 1.778667
            // (16:9 times 1.0005, the detour itself) for minutes: a nudge had
            // read the previous nudge's detour as the value to restore, so
            // every nudge after it set the value already in place, mpv saw
            // no change and never reconfigured, and the 320x180 mini-player
            // showed the top-left of a 1673x941 picture. Nothing in the app
            // sets a real override, so anything positive here is a leftover
            // detour and goes back to mpv 0.41's default of -2 (container
            // aspect) rather than being preserved.
            let up = aspect * 1.0005, down = aspect * 0.9995
            let detour = abs((Double(current) ?? -1) - up) < 0.0001 ? down : up
            restoreAspectOverride = (Double(current) ?? 1) <= 0 ? current : "-2"
            nudgeOSDBefore = stringProperty("osd-dimensions/w")
            // Paused, no frame is coming, so mpv carries the detour to the vo
            // with a refresh seek that re-decodes from a keyframe over the
            // stream. Restored at 250ms, the original went back before that
            // frame arrived and nothing reconfigured: a paused minimize at
            // 2:05 logged three nudges "reconfigured no" and gave up with the
            // vo at 3024x1898 in a 640x360 layer. Held up to 2s, the same
            // minimize reconfigured on the first nudge.
            nudgeTimeout = stringProperty("pause") == "yes" ? 2.0 : 0.25
            PlayerLog.write(String(format: "[nudge] %@: override %@ -> %.6f, osd/w %@, layer %.0fx%.0f, paused %@", reason, current, detour, nudgeOSDBefore ?? "-", lastDrawableSize.width, lastDrawableSize.height, stringProperty("pause") ?? "-"))
            runCommand(["set", "video-aspect-override", String(format: "%.6f", detour)])
            scheduleNudgeRestore(after: 0.03)
            return true
        }

        /// Presents the paused frame again: an exact seek to where playback
        /// already is. mpv has no redraw command (`--input-cmdlist` on 0.41).
        /// Caller holds `handleLock`.
        private func refreshPausedFrame() {
            guard let position = stringProperty("time-pos") else { return }
            runCommand(["seek", position, "absolute+exact"])
        }

        private let nudgeLock = NSLock()
        private var nudgeRequestedWhilePending = false
        private var restoreAspectOverride: String?
        private var nudgeOSDBefore: String?
        private var nudgeWaitedFor: Double = 0
        private var nudgeTimeout: Double = 0.25

        /// Polls for the reconfig the detour was meant to cause, then puts
        /// the original override back. Polling rather than waiting for
        /// `MPV_EVENT_VIDEO_RECONFIG`: that event also fires for the restore
        /// itself and for every file load, and telling them apart is more
        /// state than a 30 ms check needs.
        private func scheduleNudgeRestore(after delay: Double) {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                // handleLock outside nudgeLock, the only place both are
                // held; nothing takes them the other way round.
                self.handleLock.lock()
                defer { self.handleLock.unlock() }
                guard self.mpv != nil else { return }
                self.nudgeLock.lock()
                guard let original = self.restoreAspectOverride else {
                    self.nudgeLock.unlock()
                    return
                }
                self.nudgeWaitedFor += delay
                let reconfigured = self.stringProperty("osd-dimensions/w") != self.nudgeOSDBefore
                    || self.nudgeOSDBefore == nil
                if !reconfigured && self.nudgeWaitedFor < self.nudgeTimeout {
                    self.nudgeLock.unlock()
                    self.scheduleNudgeRestore(after: 0.03)
                    return
                }
                self.restoreAspectOverride = nil
                let waited = self.nudgeWaitedFor
                self.nudgeWaitedFor = 0
                let again = self.nudgeRequestedWhilePending
                self.nudgeRequestedWhilePending = false
                self.nudgeLock.unlock()
                if DebugHooks.env("ANICAT_PLAYER_DEBUG") != nil {
                    PlayerLog.write(String(format: "[nudge] restore to %@ after %.2fs, reconfigured %@%@", original, waited, reconfigured ? "yes" : "no", again ? ", running the deferred one" : ""))
                }
                self.runCommand(["set", "video-aspect-override", original])
                // Paused, the reconfigure resized the swapchain and nothing
                // drew into it again: back from the mini-player the log had
                // "vo is 2598x1623, layer is 3024x1898; forcing a reconfig",
                // the size check passed after it, and the paused frame stayed
                // at 86% in the top-left of the window. An exact seek to
                // where playback already is decodes and presents that frame
                // at the new size without moving the position.
                if !again, self.stringProperty("pause") == "yes" {
                    self.refreshPausedFrame()
                }
                if again {
                    // Off this block, which still holds `handleLock` (an
                    // NSLock, not recursive). Inside `withHandle` on the
                    // other side: this queue is not one `stop()` waits for,
                    // and a nudge that passed its `mpv != nil` check before
                    // `stop()` took the handle could go on reading
                    // properties through the core `mpv_destroy` was freeing
                    // (found by reading the code; not seen to crash).
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.03) { [weak self] in
                        guard let self else { return }
                        _ = self.withHandle { _ in self.nudgeVideoReconfig(reason: "deferred") }
                    }
                }
            }
        }

        /// The layer size the view last applied, so the vo's own idea of
        /// its size (`osd-dimensions`) can be checked against it.
        private var _lastDrawableSize: CGSize = .zero
        private var lastDrawableSize: CGSize {
            get { crossThreadLock.withLock { _lastDrawableSize } }
            set { crossThreadLock.withLock { _lastDrawableSize = newValue } }
        }
        private var fullScreenObserver: NSObjectProtocol?
        #if os(tvOS)
        private var resumeObserver: NSObjectProtocol?
        private var modeSwitchObservers: [NSObjectProtocol] = []
        /// Set when a TV mode switch paused playback, so its end resumes
        /// only a pause this code made, not one the viewer made.
        private var heldForModeSwitch = false
        private var modeSwitchFallback: DispatchWorkItem?
        #endif
        private var _reconfigAttemptsForSize = 0
        private var reconfigAttemptsForSize: Int {
            get { crossThreadLock.withLock { _reconfigAttemptsForSize } }
            set { crossThreadLock.withLock { _reconfigAttemptsForSize = newValue } }
        }

        func drawableSizeChanged(to size: CGSize) {
            PlayerLog.write(String(format: "[nudge] drawable now %.0fx%.0f (was %.0fx%.0f)", size.width, size.height, lastDrawableSize.width, lastDrawableSize.height))
            lastDrawableSize = size
            reconfigAttemptsForSize = 0
            nudgeVideoReconfig(reason: "drawable changed")
            // And once more after the size has held still. A nudge only
            // reconfigures when a frame next passes through mpv's filters,
            // and `verifyVideoSizeIfDue` cannot catch a nudge that did
            // nothing: `osd-dimensions` already read the new size on the
            // restore that worked ("osd/w 2500" before its nudge) and on the
            // one that did not, so the check matched while the swapchain
            // stayed small.
            settleNudge?.cancel()
            let settle = DispatchWorkItem { [weak self] in self?.nudgeVideoReconfig(reason: "drawable settled") }
            settleNudge = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: settle)
        }

        private var settleNudge: DispatchWorkItem?

        /// A fullscreen transition just ended. Whatever the debounced layout
        /// path did or did not deliver during the animation, this is the one
        /// moment the layer is certainly at its final size: re-read it,
        /// then check mpv against it twice, once now and once after the
        /// stream has had a second to configure. Belt and braces for the
        /// case the report kept showing: the windowed-size picture in the
        /// top-left of a fullscreen window.
        #if os(macOS)
        @MainActor
        func fullScreenTransitionEnded(view: MpvHostView) {
            view.metalView?.syncDrawableSize()
            let layer = view.metalView?.metalLayer
            let size = layer?.drawableSize ?? .zero
            if size.width > 1 { lastDrawableSize = size }
            reconfigAttemptsForSize = 0
            nudgeVideoReconfig(reason: "fullscreen ended")
            for delay in [0.3, 1.2] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak layer] in
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        if let current = layer?.drawableSize, current.width > 1 { self.lastDrawableSize = current }
                    }
                    self.verifyVideoSizeIfDue(force: true)
                }
            }
        }
        #endif

        /// Runs on the event-loop thread after a file loads and on its idle
        /// tick: if mpv still reports the old size, nudge again. The first
        /// nudge from the size change can land while the file is still
        /// loading (a cached episode resolves in under a second, inside the
        /// fullscreen transition) and the configure that follows reads a
        /// stale size; the screenshot that motivated this showed a windowed
        /// 1280x820 picture in the top-left of a 1512x982 fullscreen window.
        private var lastSizeCheckAt: CFAbsoluteTime = 0
        func verifyVideoSizeIfDue(force: Bool = false) {
            let now = CFAbsoluteTimeGetCurrent()
            let due = crossThreadLock.withLock { () -> Bool in
                guard force || now - lastSizeCheckAt >= 0.5 else { return false }
                lastSizeCheckAt = now
                return true
            }
            guard due else { return }
            let wanted = lastDrawableSize
            if force {
                // Before any guard: a forced check that logs nothing when a
                // guard fails is what left the owner's report empty.
                let osdW = stringProperty("osd-dimensions/w") ?? "-", osdH = stringProperty("osd-dimensions/h") ?? "-"
                PlayerLog.write(String(format: "[libmpv] forced size check: osd %@x%@ layer %.0fx%.0f attempts %d", osdW, osdH, wanted.width, wanted.height, reconfigAttemptsForSize))
            }
            guard wanted.width > 1, reconfigAttemptsForSize < 3,
                  let w = stringProperty("osd-dimensions/w").flatMap(Double.init),
                  let h = stringProperty("osd-dimensions/h").flatMap(Double.init),
                  w > 0, h > 0 else { return }
            if DebugHooks.env("ANICAT_PLAYER_DEBUG") != nil || force {
                // Forced checks are rare (file load, fullscreen change), so
                // they always log: the line is what a report needs and the
                // owner cannot be asked to relaunch from a terminal for it.
                let dw = stringProperty("dwidth") ?? "-", dh = stringProperty("dheight") ?? "-"
                let mt = stringProperty("osd-dimensions/mt") ?? "-", mb = stringProperty("osd-dimensions/mb") ?? "-"
                let ml = stringProperty("osd-dimensions/ml") ?? "-", mr = stringProperty("osd-dimensions/mr") ?? "-"
                let aspect = stringProperty("video-aspect-override") ?? "-"
                PlayerLog.write(String(format: "[libmpv] size check: osd %.0fx%.0f margins t%@ b%@ l%@ r%@ dwidth/dheight %@x%@ aspect-override %@ layer %.0fx%.0f", w, h, mt, mb, ml, mr, dw, dh, aspect, wanted.width, wanted.height))
            }
            if abs(w - wanted.width) > 1 || abs(h - wanted.height) > 1 {
                // Counted only when a detour went out. A check that lands
                // while one is still held only defers, and counting those is
                // how the paused fullscreen restore ran out of attempts with
                // the vo still at 640x360 in a 3024x1898 layer.
                guard nudgeVideoReconfig(reason: force ? "forced size check" : "idle size check") else { return }
                // In place, not a read then a write: a main-thread reset to 0
                // landing between the two would be overwritten.
                crossThreadLock.withLock { _reconfigAttemptsForSize += 1 }
                PlayerLog.write(String(format: "[libmpv] vo is %.0fx%.0f, layer is %.0fx%.0f; forcing a reconfig (%d)", w, h, wanted.width, wanted.height, reconfigAttemptsForSize))
            }
        }

        /// Called where frames flow again: a seek landing, a cache stall
        /// ending. A nudge only reconfigures when a frame passes through
        /// mpv's filters, so a stalled stream spends all three attempts on
        /// nothing: fullscreen entered 0.5s into a resume at 61s, still
        /// fetching that point, used them up by 39.8s, and after the owner
        /// seeked back the 3024x1732 picture sat in the top of a 3024x1898
        /// screen with black under it for a minute, the check given up.
        func rearmSizeCheck(after reason: String) {
            guard reconfigAttemptsForSize > 0 else { return }
            PlayerLog.write("[libmpv] size check re-armed after \(reason), \(reconfigAttemptsForSize) attempts spent")
            reconfigAttemptsForSize = 0
        }

        @discardableResult
        func runCommand(_ args: [String], async: Bool = false) -> Int32 {
            guard let mpv = mpv else { return -1 }
            var cArgs = args.map { UnsafePointer<CChar>?(strdup($0)) }
            cArgs.append(nil)
            defer {
                for arg in cArgs {
                    if let a = arg { free(UnsafeMutableRawPointer(mutating: a)) }
                }
            }
            return cArgs.withUnsafeMutableBufferPointer { ptr in
                // `mpv_command_async` copies the arguments before it returns,
                // so the `defer` above may free them straight away.
                let res = async ? mpv_command_async(mpv, 0, ptr.baseAddress) : mpv_command(mpv, ptr.baseAddress)
                if res < 0 {
                    let errStr = String(cString: mpv_error_string(res))
                    print("[libmpv] mpv_command(\(args.joined(separator: " "))) error: \(errStr) (\(res))")
                }
                return res
            }
        }

        @MainActor
        func loadFile(url: String) {
            // Not the place to touch `awaitingNewFile`: `updateNSView` calls
            // this on every SwiftUI update, so during a resolve it arrives
            // repeatedly with the *outgoing* file's URL, and clearing the
            // gate here let the old file's ticks through (and started the
            // next episode at the previous one's position).
            guard url != lastLoadedURL else { return }
            pendingStreamURL = url
            guard let mpv = mpv else { return }
            lastLoadedURL = url
            // Below the guard above, never over it: `updateNSView` calls
            // this on every SwiftUI update with the URL already playing,
            // and clearing there would drop the viewer's subtitle pick on
            // the next unrelated redraw.
            explicitSubtitleTrackId = nil
            didApplyTrackMemory = false
            // The next `setPaused` goes out whatever it says: a new file is
            // where the player's wish is re-asserted over what mpv kept.
            lastPausedWritten = nil
            // paused-for-cache stays false until mpv has actually started
            // decoding, so the initial "resolving the first frame" stretch
            // has no property to key off — set it optimistically here and
            // let the first time-pos update (proof a frame decoded) clear it.
            controller.isBuffering = true
            controller.bufferingPercent = nil
            // The outgoing file's cache map drawn over the new file's
            // timeline is the wrong bar for a beat; both sources refill.
            controller.mpvBufferedRanges = []
            controller.torrentBufferedFractions = []
            if controller.currentTime > 0 {
                let startSec = String(format: "%.2f", controller.currentTime)
                mpv_set_property_string(mpv, "start", startSec)
            } else {
                mpv_set_property_string(mpv, "start", "none")
            }
            // Re-read per file, not only at mpv creation: the preference can
            // change (Settings, the detail page, the player's own Sub/Dub
            // row) while one long-lived mpv instance plays a whole binge
            // through `loadfile ... replace`, and `alang` is consumed at
            // load time.
            mpv_set_property_string(mpv, "alang", Coordinator.audioLanguages(preferDub: Coordinator.preferDubSetting()))
            let audioFilter = Coordinator.audioFilter()
            mpv_set_property_string(mpv, "af", audioFilter)
            PlayerLog.write("[audio] af \(audioFilter.isEmpty ? "none" : audioFilter)")
            // A torrent stream is a loopback URL, so mpv has no directory to
            // find an ordered-chapters release's OP/ED files in and played
            // episodes without them. The engine lists the torrent's other
            // files instead; empty for a local file keeps mpv's own scan.
            let segments = url.contains("/torrent-stream?")
                ? url.replacingOccurrences(of: "/torrent-stream?", with: "/torrent-segments?") : ""
            mpv_set_property_string(mpv, "ordered-chapters-files", segments)
            runCommand(["loadfile", url, "replace"])
            print("[libmpv] Playing stream: \(url)")
        }

        func clearLoadedURL() {
            lastLoadedURL = nil
            pendingStreamURL = nil
        }

        // On the phone the transport controls hand mpv their value and
        // return, rather than waiting for its core thread to answer.
        // `mpv_set_property` blocks until the core has serviced it, and the
        // core is busy for as long as a seek into pieces the swarm has not
        // delivered or a track switch takes; the main thread waited with it,
        // so on a weak link a tap on pause or a volume swipe froze the whole
        // UI instead of just lagging the sound. `updateHostView` also repeats
        // `setPaused` on every SwiftUI update, which made that a stall per
        // redraw. The Mac keeps the synchronous calls its seek and
        // paused-frame paths were written against.
        #if os(iOS)
        private static let asyncTransport = true
        #else
        private static let asyncTransport = false
        #endif

        private func setTransport(_ name: String, flag: Bool) {
            guard let mpv = mpv else { return }
            var value: Int32 = flag ? 1 : 0
            if Self.asyncTransport {
                mpv_set_property_async(mpv, 0, name, MPV_FORMAT_FLAG, &value)
            } else {
                mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &value)
            }
        }

        private func setTransport(_ name: String, double: Double) {
            guard let mpv = mpv else { return }
            var value = double
            if Self.asyncTransport {
                mpv_set_property_async(mpv, 0, name, MPV_FORMAT_DOUBLE, &value)
            } else {
                mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &value)
            }
        }

        func setPaused(_ paused: Bool) {
            guard mpv != nil, paused != lastPausedWritten else { return }
            lastPausedWritten = paused
            setTransport("pause", flag: paused)
        }

        func seek(to seconds: Double) {
            #if os(tvOS)
            // Silent until playback restarts, then faded back in. On a real
            // Apple TV the sound after a seek started at full level in the
            // middle of a waveform: "audio is rough when seeking its like an
            // abrupt cut".
            fadeGeneration += 1
            // mpv's own flag: this runs off the main actor.
            if stringProperty("mute") != "yes" {
                fadePending = true
                setTransport("volume", double: 0)
                // A seek that never restarts playback (a failed one) must
                // not leave the episode silent.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    MainActor.assumeIsolated { self?.fadeInAfterSeek() }
                }
            }
            #endif
            runCommand(["seek", String(format: "%.2f", seconds), "absolute"], async: Self.asyncTransport)
        }

        #if os(tvOS)
        private var fadePending = false
        private var fadeGeneration = 0

        /// 200 ms back to the viewer's level in 20 ms steps. A newer seek
        /// bumps the generation and this one stops where it is.
        @MainActor
        func fadeInAfterSeek() {
            guard fadePending else { return }
            fadePending = false
            let generation = fadeGeneration
            let target = controller.volume * 100
            Task { @MainActor [weak self] in
                for step in 1...10 {
                    try? await Task.sleep(for: .milliseconds(20))
                    guard let self, self.fadeGeneration == generation else { return }
                    self.setTransport("volume", double: target * Double(step) / 10)
                }
            }
        }
        #endif

        func setVolume(_ volume: Double) { setTransport("volume", double: volume * 100) }

        func setMuted(_ muted: Bool) { setTransport("mute", flag: muted) }

        func setSpeed(_ rate: Double) { setTransport("speed", double: rate) }

        /// `sub-scale`, which mpv applies to ASS as well under the default
        /// `sub-ass-override=yes`. Scale only, no colour or border: those
        /// need `force`, which throws away the release's typesetting.
        func setSubtitleScale(_ scale: Double) {
            guard let mpv = mpv else { return }
            var value = scale
            mpv_set_property(mpv, "sub-scale", MPV_FORMAT_DOUBLE, &value)
        }

        /// ASS places dialogue against the video, and filled, the video runs
        /// past the screen: the bottom line was cut in half on the 17 Pro.
        /// `sub-ass-use-margins` does not help, because mpv clamps the
        /// overhang to zero before libass sees it. So the dialogue styles'
        /// `MarginV` is raised by the crop instead; signs with their own
        /// position still crop with the picture, as in the system player.
        func setPanscan(_ amount: Double) {
            guard let mpv = mpv else { return }
            var value = amount
            mpv_set_property(mpv, "panscan", MPV_FORMAT_DOUBLE, &value)
        }

        func setFillScreen(_ fill: Bool, crop: Double) {
            guard let mpv = mpv else { return }
            var value: Double = fill ? 1 : 0
            mpv_set_property(mpv, "panscan", MPV_FORMAT_DOUBLE, &value)
            fillCrop = crop
            setSubtitleStyle(SubtitleStyle.current)
        }

        /// ASS releases through named-style overrides, text subtitles through
        /// the `sub-*` options; `SubtitleStyle` says why not `force`. A
        /// failed set (an option this libmpv does not know) is ignored: the
        /// rest of the look still applies, and a subtitle is not worth an
        /// error in the middle of an episode.
        func setSubtitleStyle(_ style: SubtitleStyle) {
            guard let mpv = mpv else { return }
            let lift = fillCrop + subtitleLift
            mpv_set_property_string(mpv, "sub-ass-style-overrides", style.assOverrides(playResY: scriptHeight, styles: dialogueStyles, liftingBy: lift))
            for (name, value) in style.textOptions {
                mpv_set_property_string(mpv, name, value)
            }
            // Text subtitles do not go through the ASS styles; their bottom
            // margin is in 720-line units, and 22 is mpv's own default.
            mpv_set_property_string(mpv, "sub-margin-y", "\(Int(22 + lift * 720))")
            // Blu-ray and DVD subtitles are pictures placed in the frame; no
            // margin moves them, so the official PGS track of Kono Oto
            // Tomare S2 kept its dialogue under the glow-filled bar with
            // every margin raised. `sub-pos` shifts the pictures up. Text
            // tracks keep 100: on ASS it moves signs along with dialogue.
            let codec = stringProperty("current-tracks/sub/codec") ?? ""
            let isImage = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"].contains(codec)
            mpv_set_property_string(mpv, "sub-pos", isImage ? "\(Int((100 - lift * 100).rounded()))" : "100")
        }

        /// The TV's controls lifting the dialogue clear of them; see
        /// `PlayerController.liftSubtitles`. Same route as the fill crop.
        func setSubtitleLift(_ share: Double) {
            guard mpv != nil else { return }
            subtitleLift = share
            setSubtitleStyle(SubtitleStyle.current)
        }

        /// Cycles off / 90 CW / 90 CCW, same three states and same reasoning
        /// as the Lua script's `toggle_sideways` in the Tauri build: `vf`
        /// with the `sub` filter ahead of `lavfi=[transpose=...]` bakes
        /// subtitles into the frame before the rotation (so they turn with
        /// the picture) rather than leaving them on the unrotated OSD like a
        /// bare `--video-rotate` would. Hardware decode is turned off first
        /// — with videotoolbox frames the `sub` filter silently renders
        /// nothing and lavfi fails to configure at all ("Impossible to
        /// convert between the formats"), verified against mpv/macOS in the
        /// Tauri build — and restored once back to the off state.
        @MainActor
        func cycleSideways() {
            guard let mpv = mpv else { return }
            let next = (controller.sidewaysState + 1) % 3
            if next == 1 {
                applyInterpolation(enabled: false)
                lastInterpolationState = nil
            }
            controller.sidewaysState = next

            if next == 1 && sidewaysSavedHwdec == nil {
                if let cstr = mpv_get_property_string(mpv, "hwdec") {
                    sidewaysSavedHwdec = String(cString: cstr)
                    mpv_free(cstr)
                }
                mpv_set_option_string(mpv, "hwdec", "no")
            }

            switch next {
            case 0:
                runCommand(["vf", "clr", ""])
                if let saved = sidewaysSavedHwdec {
                    mpv_set_option_string(mpv, "hwdec", saved)
                    sidewaysSavedHwdec = nil
                }
                applyInterpolation(enabled: controller.isSmoothMotionActive)
            case 1:
                runCommand(["vf", "set", "sub,lavfi=[transpose=clock]"])
            default:
                runCommand(["vf", "set", "sub,lavfi=[transpose=cclock]"])
            }
        }

        @MainActor
        func applyAnime4K(enabled: Bool) {
            #if os(iOS)
            // iOS does not upscale, by decision: a phone screen gains nothing
            // a viewer can see and the setting is not offered there, so
            // nothing on iOS ever sends `glsl-shaders`. tvOS runs a lighter
            // chain (`Anime4KPreset.tvShaderFileNames`).
            _ = enabled
            #else
            // The toggle is the user's wish; anime-only is the file's say.
            // Compared after both so a film following an episode clears the
            // chain even though the toggle never moved.
            let wanted = enabled && !controller.isLiveAction
            guard let mpv = mpv, wanted != lastAnime4KState else { return }
            lastAnime4KState = wanted

            let shaderString: String
            if wanted {
                shaderString = Anime4KPreset.on.resolveMpvShaderString()
            } else {
                shaderString = ""
            }

            mpv_set_property_string(mpv, "glsl-shaders", shaderString)
            if shaderString.isEmpty {
                print(enabled ? "[libmpv] Anime4K off: live action" : "[libmpv] Anime4K disabled")
            } else {
                print("[libmpv] Applied Anime4K \(Anime4KPreset.on.shaderFileNames.count)-shader pipeline")
            }
            #endif
        }

        /// Smooth motion: `smooth_vt` (our MPVKit fork's FFmpeg) generates frames across camera
        /// moves only. Under its own label, so it comes and goes without touching the rest of
        /// the chain.
        @MainActor
        func applyInterpolation(enabled: Bool) {
            // Sideways mode owns the chain (`vf set`) and burns subtitles in ahead of the
            // turn; interpolating those would smear the text. Re-applied when it ends.
            let enabled = enabled && !smoothBlockedByContent
            guard let mpv, controller.sidewaysState == 0, enabled != lastInterpolationState else { return }
            let was = lastInterpolationState
            lastInterpolationState = enabled
            // Zero-copy VideoToolbox frames never reach a software filter: mpv kept the
            // filter in the chain and went on showing 24 fps (estimated-vf-fps 23.976).
            // The copy mode hands it the same hardware-decoded frames in memory.
            let hwdec = stringProperty("hwdec")
            if enabled {
                if hwdec == "videotoolbox" { mpv_set_property_string(mpv, "hwdec", "videotoolbox-copy") }
                if runCommand(["vf", "add", "@smooth:lavfi=[format=nv12,smooth_vt]"]) < 0 {
                    // A libavfilter without the filter: back to zero-copy decoding.
                    if hwdec == "videotoolbox" { mpv_set_property_string(mpv, "hwdec", "videotoolbox") }
                    lastInterpolationState = false
                    PlayerLog.write("[smooth] filter could not be added; playing without it")
                } else {
                    PlayerLog.write("[smooth] on (hwdec \(hwdec ?? "-") -> \(stringProperty("hwdec") ?? "-"))")
                }
            } else if was == true {
                runCommand(["vf", "remove", "@smooth"])
                if hwdec == "videotoolbox-copy" { mpv_set_property_string(mpv, "hwdec", "videotoolbox") }
                PlayerLog.write("[smooth] off")
            }
        }

        #if os(tvOS)
        /// Asks the TV for the file's frame rate and dynamic range. Without
        /// it the box stays in its menu mode (often 4K HDR or Dolby Vision at
        /// 60 Hz): 23.976 fps judders against 60 Hz, and an SDR picture is
        /// converted into HDR, which on a real Apple TV looked off. HDR10
        /// and HLG files ask for their own mode, which mpv fills through
        /// `target-colorspace-hint`. Acts only with Settings > Video and
        /// Audio > Match Content turned on.
        @MainActor
        func matchDisplay(fps: Double, width: Int, height: Int, gamma: String) {
            // The selector check keeps a build without AVKit linked playing
            // instead of aborting on an unrecognized selector.
            guard fps > 0, width > 0, height > 0,
                  let window = hostView?.window,
                  window.responds(to: NSSelectorFromString("avDisplayManager")) else { return }
            let transfer: CFString
            let range: String
            switch gamma {
            case "pq": transfer = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ; range = "HDR10"
            case "hlg": transfer = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG; range = "HLG"
            default: transfer = kCMFormatDescriptionTransferFunction_ITU_R_709_2; range = "SDR"
            }
            let hdr = range != "SDR"
            // Only a real change is sent. Every video reconfig (a mid-file one
            // and each episode change) asked again for the mode already set,
            // and on a real Apple TV the repeat came with a burst of dropped
            // frames (15, at 14 fps) and, at the next episode, a freeze.
            let key = String(format: "%.3f %@", fps, range)
            guard key != lastDisplayRequest || displayMatchedWindow !== window else { return }
            lastDisplayRequest = key
            let extensions: [CFString: Any] = [
                kCMFormatDescriptionExtension_TransferFunction: transfer,
                kCMFormatDescriptionExtension_ColorPrimaries: hdr ? kCMFormatDescriptionColorPrimaries_ITU_R_2020 : kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
                kCMFormatDescriptionExtension_YCbCrMatrix: hdr ? kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 : kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
            ]
            var format: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: hdr ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                width: Int32(width),
                height: Int32(height),
                extensions: extensions as CFDictionary,
                formatDescriptionOut: &format
            ) == noErr, let format else { return }
            window.avDisplayManager.preferredDisplayCriteria = AVDisplayCriteria(
                refreshRate: Float(fps),
                formatDescription: format
            )
            displayMatchedWindow = window
            PlayerLog.write(String(format: "[display] asked for %.3f Hz %@", fps, range))
        }

        /// The box woke from sleep with a paused episode on screen. The
        /// owner: the stream "looked not sharp" after resuming. Sleep hands
        /// the HDMI link back to the box's menu mode, and `matchDisplay`
        /// skips a mode it already asked for, so nothing asked again; the
        /// swapchain also outlives the sleep at whatever size it had. A
        /// nudge reconfigures the output, which re-reads the drawable and
        /// runs `matchDisplay` again with the request forgotten.
        @MainActor
        private func holdForModeSwitch() {
            guard let mpv, !heldForModeSwitch else { return }
            var paused: Int32 = 0
            mpv_get_property(mpv, "pause", MPV_FORMAT_FLAG, &paused)
            PlayerLog.write("[display] mode switch started, \(paused != 0 ? "already paused" : "holding playback")")
            guard paused == 0 else { return }
            heldForModeSwitch = true
            // `setPaused` skips a value it believes it already wrote, and the
            // wake reopen writes "pause" past it.
            lastPausedWritten = nil
            setPaused(true)
            // An end notification that never comes must not leave the
            // episode paused with nothing on screen saying why.
            let fallback = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.releaseModeSwitchHold(reason: "8 s fallback") }
            }
            modeSwitchFallback = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: fallback)
        }

        @MainActor
        private func releaseModeSwitchHold(reason: String) {
            modeSwitchFallback?.cancel()
            modeSwitchFallback = nil
            guard heldForModeSwitch else { return }
            heldForModeSwitch = false
            PlayerLog.write("[display] resuming playback: \(reason)")
            lastPausedWritten = nil
            setPaused(false)
        }

        @MainActor
        func redisplayAfterResume(view: MpvHostView?) {
            lastDisplayRequest = nil
            // Asking again for the same criteria is not a change to tvOS: on
            // the box every wake logged "asked for 23.976 Hz SDR" and no
            // mode switch, so the episode played in the menu mode, SDR
            // converted to HDR. The owner: "the quality looks reduced", fixed
            // only by restarting the episode, whose close clears the request.
            // Clearing it here makes the next ask a real one.
            displayMatchedWindow?.avDisplayManager.preferredDisplayCriteria = nil
            view?.metalView?.syncDrawableSize()
            reconfigAttemptsForSize = 0
            PlayerLog.write("[display] resumed, asking again")
            nudgeVideoReconfig(reason: "resumed")
            reopenStreamAfterResume()
        }

        /// Sleep also closes the loopback connection mpv reads the episode
        /// through. On the box the first Play after waking read nothing, mpv
        /// took that for the end of the file at 1421 of 1421 s, and the app
        /// marked the episode watched on AniList and started the next one,
        /// from 0:32. The same file is opened again at the same second, still
        /// paused, so Play reads through a fresh connection.
        ///
        /// The listener dies in the same sleep: the first reopen on the box
        /// got "Connection refused" on 127.0.0.1:62681 and failed with
        /// "loading failed". The engine checks the listener and binds a new
        /// port when it is gone; the load waits for that URL.
        @MainActor
        private func reopenStreamAfterResume() {
            guard let mpv, let url = lastLoadedURL, controller.currentTime > 0 else { return }
            var paused: Int32 = 1
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &paused)
            // Ticks from the dying read must not count: they are what said
            // "1421 s". Cleared again by MPV_EVENT_FILE_LOADED.
            controller.awaitingNewFile = true
            // `lastLoadedURL` stays set while the port is fetched, so a
            // SwiftUI update in between does not load the dead URL.
            let reopen: @MainActor (String?) -> Void = { [weak self] fresh in
                guard let self, self.lastLoadedURL == url else { return }
                let target = fresh ?? url
                self.lastLoadedURL = nil
                PlayerLog.write(String(format: "[stream] resumed: reopening at %.1fs", self.controller.currentTime) + " via \(target)")
                self.loadFile(url: target)
            }
            if let refresh = controller.onRefreshStreamURL { refresh(reopen) } else { reopen(nil) }
        }
        #endif

        // Backward compatibility overload
        @MainActor
        func applyAnime4K(preset: Anime4KPreset) {
            applyAnime4K(enabled: preset != .off)
        }

        /// Selects the loaded file's audio track whose language matches the
        /// Sub/Dub choice, and the subtitle track that goes with it. Walks
        /// `track-list/N/...` sub-properties rather than parsing the whole
        /// MPV_FORMAT_NODE list, same reason as `trackList` below. A file
        /// with no track in the wanted language is left alone — a
        /// single-audio sub release has nothing to switch to, and forcing
        /// `aid` there would only mute it. Returns whether a matching audio
        /// track was found, so the caller can say so instead of reporting a
        /// switch that did not happen.
        @discardableResult
        func selectAudioLanguage(preferDub: Bool) -> Bool {
            guard let mpv else { return false }
            // Switching language re-decides the subtitles, an earlier hand
            // pick included: English subtitles stayed on over the dub.
            explicitSubtitleTrackId = nil
            defer { applySubtitlePreference(preferDub: preferDub) }
            // Re-applied on the next file too: `alang` is a load-time option,
            // so setting it here is what makes the choice stick across an
            // auto-next transition within the same mpv instance.
            mpv_set_property_string(mpv, "alang", Coordinator.audioLanguages(preferDub: preferDub))
            guard let countString = stringProperty("track-list/count"),
                  let count = Int(countString) else { return false }
            // Says what the release actually carries: "dub doesn't work" is
            // two different bugs depending on whether the file has a second
            // audio track at all, and nothing else in the app prints it.
            let audioTracks = (0..<count)
                .filter { stringProperty("track-list/\($0)/type") == "audio" }
                .map { "\(stringProperty("track-list/\($0)/id") ?? "?"):\(stringProperty("track-list/\($0)/lang") ?? "-")/\(stringProperty("track-list/\($0)/title") ?? "-")" }
            print("[libmpv] audio tracks: \(audioTracks.joined(separator: ", "))")
            for index in 0..<count {
                guard stringProperty("track-list/\(index)/type") == "audio" else { continue }
                // The same test the menu and the after-load check use, so the
                // track this picks is the one they count. A dub-only release
                // often labels neither language, so "dub" in the title is the
                // only signal left.
                let track = PlayerTrack(
                    id: "", lang: stringProperty("track-list/\(index)/lang"),
                    title: stringProperty("track-list/\(index)/title"), isSelected: false, isForced: false)
                guard preferDub ? track.isEnglishAudio : track.isJapaneseAudio,
                      let id = stringProperty("track-list/\(index)/id") else { continue }
                mpv_set_property_string(mpv, "aid", id)
                return true
            }
            return false
        }

        /// Puts `sid` where the new audio language wants it: a full English
        /// track for Sub, a signs-and-songs one for Dub, and whatever the
        /// viewer picked from the subtitle list over both.
        ///
        /// Nothing on this path used to write `sid`, so the track mpv chose
        /// when the file loaded was the track the viewer kept for the rest
        /// of the episode however many times the audio changed under it —
        /// which is how a Sub, Dub, Sub round trip ended up on the signs
        /// track the dub had been given.
        private func applySubtitlePreference(preferDub: Bool) {
            guard let mpv else { return }
            let subtitles = trackList().subtitle
            guard let wanted = PlayerTrack.preferredSubtitle(
                preferDub: preferDub,
                tracks: subtitles,
                explicit: explicitSubtitleTrackId
            ) else { return }
            // Written even when the list says that track is already
            // selected: this runs microseconds after the `aid` write above,
            // and mpv's track reconfig has not finished by the time
            // `mpv_set_property` returns, so those flags are the ones from
            // before the audio switch. Setting `sid` to the track already
            // showing costs nothing; trusting a stale flag costs the pick.
            mpv_set_property_string(mpv, "sid", wanted)
        }

        /// Puts back the audio and subtitle languages this title was last
        /// watched with, over whatever mpv's own load-time `alang` selection
        /// landed on. Runs once per file and only for a title that has a
        /// remembered pick, so a title with no memory is still governed by
        /// the global Sub/Dub choice exactly as before.
        ///
        /// Called from the event loop's own thread, which is the one thread
        /// allowed to make the blocking property reads `trackList` is built
        /// out of.
        func applyTrackMemory(_ memory: PlayerController.TrackMemory?) {
            guard mpv != nil, !didApplyTrackMemory else { return }
            didApplyTrackMemory = true
            let tracks = trackList()
            var audio = tracks.audio.first(where: \.isSelected)
            defer { applySubtitleRule(forAudio: audio) }
            guard let memory else { return }
            if let lang = memory.audioLang {
                // The remembered subtitles went with a remembered audio
                // language: when this file does not have it, the language
                // rule decides instead. Restored anyway, a Sub episode's
                // English track came back over a dub.
                guard let match = Self.matchTrack(in: tracks.audio, lang: lang, title: nil) else { return }
                mpv_set_property_string(mpv, "aid", match.id)
                audio = match
            } else if !Self.restoresLoneSubtitle(preferDub: Self.preferDubSetting(), audio: audio) {
                // A subtitle picked on its own stores no audio language.
                // It comes back under Sub, but not over an English dub.
                return
            }
            if let lang = memory.subtitleLang,
               let match = Self.matchTrack(in: tracks.subtitle, lang: lang, title: memory.subtitleTitle) {
                // Through `selectSubtitleTrack`, so the remembered id lands
                // in `explicitSubtitleTrackId` too: a remembered pick is a
                // pick made by hand, one episode earlier, and without that a
                // Sub/Dub toggle later in this file would run the language
                // rule straight over the top of it.
                selectSubtitleTrack(id: match.id)
            }
        }

        static func restoresLoneSubtitle(preferDub: Bool, audio: PlayerTrack?) -> Bool {
            !(preferDub && audio?.isEnglishAudio == true)
        }

        /// The track a remembered language names. The stored title decides
        /// between two tracks of one language and is only ever a tiebreak —
        /// a release that dropped the "Full Subtitles" track still gets its
        /// English one rather than nothing.
        static func matchTrack(in tracks: [PlayerTrack], lang: String, title: String?) -> PlayerTrack? {
            let sameLanguage = tracks.filter {
                ($0.lang ?? "").caseInsensitiveCompare(lang) == .orderedSame
            }
            if let title,
               let named = sameLanguage.first(where: {
                   ($0.title ?? "").caseInsensitiveCompare(title) == .orderedSame
               }) {
                return named
            }
            return sameLanguage.first
        }

        /// The Sub/Dub preference, in the one vocabulary `anicat_sub_dub` is
        /// stored in by both Settings and the detail page's AUDIO toggle.
        static func preferDubSetting() -> Bool {
            UserDefaults.standard.string(forKey: "anicat_sub_dub") == "Dubbed"
        }

        /// Releases are mastered quiet and wide: two cached SubsPlease
        /// episodes measured -24.4 and -22.0 LUFS against the -14 that
        /// Spotify and YouTube sit at, with 3.8 dB of peak headroom, so
        /// plain gain would clip. Absent key means on.
        ///
        /// Not `loudnorm`: it holds 3 s of lookahead and mpv flushes the
        /// chain on every seek, so after a skip the picture ran on with no
        /// sound for ~3 s (a tester's report; first output frame measured at
        /// 2.57 s under `ffmpeg -re`). This `dynaudnorm` answers in 0.40 s
        /// and brings a Kono Oto Tomare 2 episode from -24.6 to -16.6 LUFS
        /// with a -3.9 dBFS peak, where `loudnorm` gave -16.7 and -1.5. It
        /// costs dynamics (5.7 LU of range against 8.7). The defaults
        /// (f=500, g=31) took 15.5 s to answer; a wider window is slower
        /// still, and p=0.5 left it 1.5 LU quieter.
        ///
        /// Dialogue boost goes first: a compressor lifts quiet speech against
        /// loud effects and score, then less rumble and more of the speech
        /// band. Every filter in it takes any channel layout, so a 5.1 film
        /// keeps its surround; a downmix that raises the centre channel would
        /// have to know the layout before the file opens, and a `pan` naming
        /// a channel the file lacks fails the chain and plays silence. The
        /// compressor's makeup and the speech band add gain, so without
        /// normalize a limiter keeps the boost from clipping.
        static func audioFilter() -> String {
            let d = UserDefaults.standard
            let normalize = d.object(forKey: "anicat_normalize_audio") == nil || d.bool(forKey: "anicat_normalize_audio")
            let boost = d.bool(forKey: PlayerController.dialogueBoostKey)
            var chain: [String] = []
            if boost {
                chain += ["acompressor=threshold=0.125:ratio=3:attack=20:release=250:makeup=2",
                          "equalizer=f=150:t=o:w=2:g=-4",
                          "equalizer=f=2500:t=o:w=2:g=5"]
            }
            if normalize {
                chain.append("dynaudnorm=f=150:g=5:p=0.6:m=6:s=0")
            } else if boost {
                chain.append("alimiter=limit=0.89")
            }
            return chain.isEmpty ? "" : "lavfi=[\(chain.joined(separator: ","))]"
        }

        static func audioLanguages(preferDub: Bool) -> String {
            preferDub ? "en,eng,English" : "ja,jpn,Japanese,en,eng,English"
        }

        /// The loaded file's audio and subtitle tracks, for the info
        /// popover's pickers. Walks `track-list/N/...` sub-properties for
        /// the same reason `selectAudioLanguage` does: reading them one
        /// string at a time needs no MPV_FORMAT_NODE parsing, and the
        /// alternative would be the only place in this file that does.
        func trackList() -> (audio: [PlayerTrack], subtitle: [PlayerTrack]) {
            guard let countString = stringProperty("track-list/count"),
                  let count = Int(countString) else { return (audio: [], subtitle: []) }
            var audio: [PlayerTrack] = []
            var subtitle: [PlayerTrack] = []
            for index in 0..<count {
                guard let type = stringProperty("track-list/\(index)/type"),
                      type == "audio" || type == "sub",
                      let id = stringProperty("track-list/\(index)/id") else { continue }
                let track = PlayerTrack(
                    id: id,
                    lang: stringProperty("track-list/\(index)/lang"),
                    title: stringProperty("track-list/\(index)/title"),
                    isSelected: stringProperty("track-list/\(index)/selected") == "yes",
                    isForced: stringProperty("track-list/\(index)/forced") == "yes"
                )
                if type == "audio" { audio.append(track) } else { subtitle.append(track) }
            }
            return (audio: audio, subtitle: subtitle)
        }

        func selectAudioTrack(id: String) {
            guard let mpv else { return }
            mpv_set_property_string(mpv, "aid", id)
            // The subtitles follow, as they do for the Sub/Dub switch: the TV
            // picks audio from a list and kept English subtitles on a dub.
            // Off the main thread for the track walk, through the handle lock.
            explicitSubtitleTrackId = nil
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.withHandle { _ in
                    guard let self else { return }
                    self.applySubtitleRule(forAudio: self.trackList().audio.first { $0.id == id })
                }
            }
        }

        /// Full English subtitles under Japanese audio, signs only (or none)
        /// under English audio; nothing for a language that is neither.
        private func applySubtitleRule(forAudio track: PlayerTrack?) {
            guard let track else { return }
            if track.isEnglishAudio {
                applySubtitlePreference(preferDub: true)
            } else if track.isJapaneseAudio {
                applySubtitlePreference(preferDub: false)
            }
        }

        /// `vid=no` stops the decoder and the vo without touching the audio
        /// pipeline; `auto` picks the file's default video track back up.
        /// Off the main thread like the track walks: `vid` on a 1080p
        /// H.264 stream blocks for the decoder teardown, and this is called
        /// from the background transition where the main thread has a few
        /// seconds before iOS snapshots and suspends.
        func setVideoEnabled(_ enabled: Bool) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = self?.withHandle { mpv in
                    mpv_set_property_string(mpv, "vid", enabled ? "auto" : "no")
                }
            }
        }

        /// `nil` is the Off row. The id is remembered so a later Sub/Dub
        /// toggle re-applies it instead of overruling a choice the viewer
        /// made by hand — see `PlayerTrack.preferredSubtitle`.
        func selectSubtitleTrack(id: String?) {
            guard let mpv else { return }
            let value = id ?? PlayerTrack.off
            explicitSubtitleTrackId = value
            mpv_set_property_string(mpv, "sid", value)
        }

        /// One mpv string property, or `nil` when it is unset — mpv returns
        /// an empty string for a track with no language tag, and every
        /// caller here wants that to read as "absent".
        /// When `demuxer-cache-state` was last read back; see the observer.
        var lastCacheStateRead: CFTimeInterval = 0
        /// When `paused-for-cache` last went true, nil while playing.
        var cacheStallBegan: CFTimeInterval?
        var isSeeking = false
        /// The last `[decoder]` line written; see the `hwdec-current` event.
        var lastDecoderLine: String?
        /// The current ASS track's script height (PlayResY), which a
        /// subtitle style's sizes and widths are scaled into. Written from
        /// the event loop, read from the main actor's style callback.
        private let scriptHeightLock = NSLock()
        private var _scriptHeight: Double = 360
        var scriptHeight: Double {
            get { scriptHeightLock.lock(); defer { scriptHeightLock.unlock() }; return _scriptHeight }
            set { scriptHeightLock.lock(); _scriptHeight = newValue; scriptHeightLock.unlock() }
        }
        /// The current ASS track's dialogue styles, the ones a subtitle
        /// style restyles; same writer and reader as `scriptHeight`.
        private var _dialogueStyles = ["Default"]
        var dialogueStyles: [String] {
            get { scriptHeightLock.lock(); defer { scriptHeightLock.unlock() }; return _dialogueStyles }
            set { scriptHeightLock.lock(); _dialogueStyles = newValue; scriptHeightLock.unlock() }
        }
        /// Read by `setSubtitleStyle`, which the event loop calls off the main
        /// thread when a new file's script height arrives.
        private var _fillCrop: Double = 0
        var fillCrop: Double {
            get { scriptHeightLock.lock(); defer { scriptHeightLock.unlock() }; return _fillCrop }
            set { scriptHeightLock.lock(); _fillCrop = newValue; scriptHeightLock.unlock() }
        }
        /// Same reader and lock as `fillCrop`.
        private var _subtitleLift: Double = 0
        var subtitleLift: Double {
            get { scriptHeightLock.lock(); defer { scriptHeightLock.unlock() }; return _subtitleLift }
            set { scriptHeightLock.lock(); _subtitleLift = newValue; scriptHeightLock.unlock() }
        }

        /// mpv's `demuxer-cache-state/seekable-ranges` as spans in seconds.
        func cachedSeekableRanges() -> [BufferedSpan] {
            guard let countString = stringProperty("demuxer-cache-state/seekable-ranges/count"),
                  let count = Int(countString), count > 0 else { return [] }
            return (0..<count).compactMap { index in
                guard let start = stringProperty("demuxer-cache-state/seekable-ranges/\(index)/start").flatMap(Double.init),
                      let end = stringProperty("demuxer-cache-state/seekable-ranges/\(index)/end").flatMap(Double.init),
                      end > start else { return nil }
                return BufferedSpan(start: start, end: end)
            }
        }

        /// What mpv itself knows about the stream, as panel rows. Called
        /// inside `withHandle`, off the main thread.
        func streamDetailRows() -> [StreamDetailRow] {
            func prop(_ name: String) -> String? { stringProperty(name) }
            var rows: [StreamDetailRow] = []
            let codec = prop("video-codec") ?? prop("video-format")
            let w = prop("video-params/w"), h = prop("video-params/h")
            let size = (w != nil && h != nil) ? "\(w!)x\(h!)" : nil
            let fps = prop("container-fps").flatMap(Double.init).map { String(format: "%.3f fps", $0) }
            rows.append(StreamDetailRow("Video", [codec, size, fps].compactMap { $0 }.joined(separator: ", ")))
            if let out = prop("video-out-params/dw"), let outH = prop("video-out-params/dh") {
                rows.append(StreamDetailRow("Displayed", "\(out)x\(outH)"))
            }
            rows.append(StreamDetailRow("Decoder", prop("hwdec-current").map { $0 == "no" ? "software" : $0 } ?? "software"))
            if let pix = prop("video-params/pixelformat") {
                rows.append(StreamDetailRow("Pixel format", [pix, prop("video-params/colormatrix"), prop("video-params/primaries")].compactMap { $0 }.joined(separator: ", ")))
            }
            let audio = [prop("audio-codec-name"), prop("audio-params/hr-channels"), prop("audio-params/samplerate").map { "\($0) Hz" }]
                .compactMap { $0 }.joined(separator: ", ")
            if !audio.isEmpty { rows.append(StreamDetailRow("Audio", audio)) }
            let vbr = prop("video-bitrate").flatMap(Double.init).map { String(format: "%.1f Mbps video", $0 / 1_000_000) }
            let abr = prop("audio-bitrate").flatMap(Double.init).map { String(format: "%.0f kbps audio", $0 / 1000) }
            let bitrate = [vbr, abr].compactMap { $0 }.joined(separator: ", ")
            if !bitrate.isEmpty { rows.append(StreamDetailRow("Bitrate", bitrate)) }
            if let cached = prop("demuxer-cache-duration").flatMap(Double.init) {
                rows.append(StreamDetailRow("Read ahead", String(format: "%.1fs", cached)))
            }
            let drops = [prop("frame-drop-count").map { "\($0) vo" }, prop("decoder-frame-drop-count").map { "\($0) decoder" }]
                .compactMap { $0 }.joined(separator: ", ")
            if !drops.isEmpty { rows.append(StreamDetailRow("Dropped frames", drops)) }
            if let vf = prop("vf"), !vf.isEmpty { rows.append(StreamDetailRow("Filters", vf)) }
            if let shaders = prop("glsl-shaders"), !shaders.isEmpty {
                let count = shaders.split(separator: ":").count
                rows.append(StreamDetailRow("Shaders", "\(count) loaded"))
            }
            rows.append(StreamDetailRow("Container", [prop("file-format"), prop("file-size").flatMap(Double.init).map { String(format: "%.0f MB", $0 / 1_048_576) }].compactMap { $0 }.joined(separator: ", ")))
            rows.append(StreamDetailRow("Source", prop("path") ?? "none"))
            return rows
        }

        func stringProperty(_ name: String) -> String? {
            guard let mpv else { return nil }
            guard let cstr = mpv_get_property_string(mpv, name) else { return nil }
            defer { mpv_free(cstr) }
            let value = String(cString: cstr)
            return value.isEmpty ? nil : value
        }

        /// Samples a frame if one is due and it is a sane moment to ask for
        /// one, and publishes the result. Nothing is asked of mpv during a
        /// resolve or a cache stall: `screenshot-raw` blocks on a core that
        /// is itself waiting on the swarm, which is the one situation where a
        /// slow screenshot would be the player's own fault.
        /// True once the drawable-side sampler is installed; the
        /// `screenshot-raw` path below then stays idle and only serves the
        /// iOS Simulator, whose drawables have no presented handler.
        nonisolated(unsafe) var usesMetalAmbientSampler = false

        func sampleAmbientIfDue() async {
            guard ambientGlowAvailable, !usesMetalAmbientSampler else { return }
            // Checked before the main-actor hop below, not after: this runs
            // on every 50ms idle tick, and hopping twenty times a second to
            // read three booleans that matter once a second is the whole
            // cost of the feature in the steady state.
            guard ambientGate.isDue(at: CFAbsoluteTimeGetCurrent()) else { return }
            let ready = await MainActor.run {
                !self.controller.awaitingNewFile && !self.controller.isBuffering && self.controller.isPlaying
            }
            guard ready, let frame = sampleAmbientFrame() else {
                if ambientGate.gaveUp {
                    await MainActor.run { self.controller.ambientSamplingStopped() }
                }
                return
            }
            // Same bar detection the Metal sampler does, so the escape
            // hatch does not quietly lose the encoded-letterbox case that
            // `AmbientContentInset` exists for.
            let inset = AmbientGlow.centredBars(AmbientGlow.contentInset(of: frame) ?? .zero)
            let crop = inset.apply(to: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
            let cropped = crop.width >= 1 && crop.height >= 1 ? (frame.cropping(to: crop) ?? frame) : frame
            await MainActor.run {
                self.controller.setAmbientFrame(cropped, inset: inset)
            }
        }

        /// The interval, the 15ms budget and the give-up rule. See
        /// `AmbientSampleGate`.
        private var ambientGate = AmbientSampleGate()
        /// How many samples have had their cost printed. The timing line is
        /// the only way to see what this feature costs on a given machine,
        /// and printing it once a second for a 24-minute episode would bury
        /// every other line in the log.
        private var ambientSamplesLogged = 0
        private static let ambientSamplesToLog = 3

        /// One `screenshot-raw` downscaled to a thumbnail, or nil when it is
        /// not due, not possible, or has been given up on.
        ///
        /// Called from the event loop rather than from a timer of its own.
        /// `stop()` blocks on `eventLoopStopped` before it frees anything,
        /// precisely because a second thread touching `mpv` at the same
        /// moment was a crash; a sampling queue would be exactly that second
        /// thread, and nothing in `stop()` waits for one.
        func sampleAmbientFrame() -> CGImage? {
            guard let mpv else { return nil }
            let now = CFAbsoluteTimeGetCurrent()
            guard ambientGate.isDue(at: now) else { return nil }
            ambientGate.begin(at: now)
            guard UserDefaults.standard.object(forKey: "anicat_ambient_glow") as? Bool ?? true else { return nil }

            var result = mpv_node()
            var status: Int32 = -1
            "screenshot-raw".withCString { command in
                "video".withCString { flags in
                    // Built by zero-init and member assignment rather than
                    // through the imported union's initialiser: the name
                    // Swift generates for an anonymous C union is not
                    // something to pin a build to.
                    var values = [mpv_node(), mpv_node()]
                    values[0].format = MPV_FORMAT_STRING
                    values[0].u.string = UnsafeMutablePointer(mutating: command)
                    values[1].format = MPV_FORMAT_STRING
                    values[1].u.string = UnsafeMutablePointer(mutating: flags)
                    values.withUnsafeMutableBufferPointer { buffer in
                        var list = mpv_node_list()
                        list.num = 2
                        list.values = buffer.baseAddress
                        withUnsafeMutablePointer(to: &list) { listPointer in
                            var args = mpv_node()
                            args.format = MPV_FORMAT_NODE_ARRAY
                            args.u.list = listPointer
                            status = mpv_command_node(mpv, &args, &result)
                        }
                    }
                }
            }
            guard status >= 0 else {
                // "video" is refused by a build without the screenshot code,
                // and by an audio-only file. Neither is worth retrying every
                // second for the rest of the episode.
                PlayerLog.write("[glow] screenshot-raw unavailable (\(status)); falling back to the episode still")
                ambientGate.giveUp()
                return nil
            }
            defer { mpv_free_node_contents(&result) }
            let captured = CFAbsoluteTimeGetCurrent()
            let frame = Self.thumbnail(fromScreenshot: result)
            let finished = CFAbsoluteTimeGetCurrent()
            let elapsed = finished - now
            if ambientSamplesLogged < Self.ambientSamplesToLog {
                ambientSamplesLogged += 1
                PlayerLog.write(String(format: "[glow] screenshot-raw %.1fms + downscale %.1fms = %.1fms",
                                       (captured - now) * 1000, (finished - captured) * 1000, elapsed * 1000))
            }
            if elapsed > AmbientSampleGate.budget {
                PlayerLog.write(String(format: "[glow] sample took %.1fms (over budget %d/%d in a row)",
                                       elapsed * 1000, ambientGate.slowStreak + 1, AmbientSampleGate.slowSampleLimit))
            }
            let before = ambientGate.currentInterval
            ambientGate.record(elapsed: elapsed)
            if ambientGate.currentInterval != before {
                PlayerLog.write(String(format: "[glow] sampling every %.0fms now", ambientGate.currentInterval * 1000))
            }
            return frame
        }

        /// Walks the map `screenshot-raw` answers with (`w`, `h`, `stride`,
        /// `format`, `data`) down to a thumbnail.
        private static func thumbnail(fromScreenshot node: mpv_node) -> CGImage? {
            guard node.format == MPV_FORMAT_NODE_MAP, let list = node.u.list else { return nil }
            var width = 0, height = 0, stride = 0
            var order: AmbientGlow.PixelOrder?
            var data: UnsafeMutableRawPointer?
            var size = 0
            for index in 0..<Int(list.pointee.num) {
                guard let keyPointer = list.pointee.keys?[index],
                      let value = list.pointee.values?[index] else { continue }
                switch String(cString: keyPointer) {
                case "w": width = Int(value.u.int64)
                case "h": height = Int(value.u.int64)
                case "stride": stride = Int(value.u.int64)
                case "format":
                    order = value.u.string.map { AmbientGlow.PixelOrder.named(String(cString: $0)) } ?? nil
                case "data":
                    if let bytes = value.u.ba {
                        data = bytes.pointee.data
                        size = bytes.pointee.size
                    }
                default: continue
                }
            }
            guard let order, let data, size >= stride * height else { return nil }
            return AmbientGlow.thumbnail(
                bytes: data, width: width, height: height, stride: stride, order: order
            )
        }

        /// mpv's `chapter-list` for the loaded file, read through the string
        /// property form rather than `MPV_FORMAT_NODE`: the node form hands
        /// back a map that has to be walked and freed with
        /// `mpv_free_node_contents`, for a list this file already has a
        /// two-line idiom for reading (see `trackList`).
        func readChapters() -> [PlayerChapter] {
            guard let countString = stringProperty("chapter-list/count"),
                  let count = Int(countString), count > 0 else { return [] }
            var chapters: [PlayerChapter] = []
            // Two blocking property reads each. A sane release has a handful
            // of chapters; the cap is only so a malformed file cannot hold
            // the event loop for the length of its list.
            chapters.reserveCapacity(min(count, 500))
            for index in 0..<min(count, 500) {
                guard let timeString = stringProperty("chapter-list/\(index)/time"),
                      let time = Double(timeString) else { continue }
                chapters.append(PlayerChapter(
                    title: stringProperty("chapter-list/\(index)/title") ?? "",
                    time: time
                ))
            }
            return chapters
        }

        private var frameStatsTimer: DispatchSourceTimer?

        /// Dropped and late frames every 10 s of playback, in the log. "A
        /// slight visual lag" on the Apple TV could not be told apart from
        /// the upscaling load, the main thread or nothing without numbers.
        private func startFrameStatsLog() {
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + 10, repeating: 10)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.withHandle { _ in
                    let value = { (name: String) in self.stringProperty(name) ?? "-" }
                    self.crossThreadLock.withLock { self._lastFrameStats = CACurrentMediaTime() }
                    PlayerLog.write("[frames] at \(value("time-pos")) pause \(value("pause")) cache-wait \(value("paused-for-cache")) idle \(value("core-idle")) dropped \(value("frame-drop-count")) decoder-dropped \(value("decoder-frame-drop-count")) late \(value("vo-delayed-frame-count")) fps \(value("estimated-vf-fps")) display \(value("display-fps")) avsync \(value("avsync"))")
                }
            }
            timer.resume()
            frameStatsTimer = timer

            // Main-queue twin that reads only the controller: when mpv itself
            // hangs, every property read above blocks with it and the frame
            // line simply stops, which is all three freezes seen on the box
            // left behind. This one still gets written.
            let watchdog = DispatchSource.makeTimerSource(queue: .main)
            watchdog.schedule(deadline: .now() + 5, repeating: 5)
            var lastTime = -1.0
            var stillFor = 0
            var reportedSilence = false
            var lastTick = CACurrentMediaTime()
            crossThreadLock.withLock { _lastFrameStats = CACurrentMediaTime() }
            watchdog.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // This timer itself came late: the app was suspended (the
                    // box slept), so mpv's silence is the sleep, not a hang. It
                    // logged "not answered for 714 s" on waking from 12 minutes.
                    let now = CACurrentMediaTime()
                    defer { lastTick = now }
                    if now - lastTick > 15 {
                        self.crossThreadLock.withLock { self._lastFrameStats = now }
                        reportedSilence = false
                        return
                    }
                    // The frame line reads mpv every 10 s, paused or not. When
                    // those reads stop coming back mpv itself is stuck: the
                    // freeze on the box after an episode change paused first,
                    // so the playing-only check below never saw it.
                    let silent = CACurrentMediaTime() - self.crossThreadLock.withLock { self._lastFrameStats }
                    if silent > 25, !reportedSilence {
                        reportedSilence = true
                        PlayerLog.write(String(format: "[stall] mpv has not answered for %.0f s (paused %@, at %.1fs)", silent, self.controller.isPlaying ? "no" : "yes", self.controller.currentTime))
                    }
                    let c = self.controller
                    let moving = c.currentTime != lastTime
                    lastTime = c.currentTime
                    if !c.isPlaying || c.isBuffering || c.awaitingNewFile || moving {
                        stillFor = 0
                        return
                    }
                    stillFor += 5
                    if stillFor == 10 {
                        PlayerLog.write(String(format: "[stall] playing, not buffering, position stuck at %.1fs for 10 s", c.currentTime))
                    }
                }
            }
            watchdog.resume()
            stallWatchdog = watchdog
        }

        private var stallWatchdog: DispatchSourceTimer?
        /// When the frame line last got its answers from mpv; under
        /// `crossThreadLock`.
        private var _lastFrameStats: CFTimeInterval = 0

        private func startEventLoop() {
            guard let mpv = mpv else { return }
            let eventLoopStopped = eventLoopStopped

            Task.detached(priority: .userInitiated) { [weak self, mpv] in
                while true {
                    let event = mpv_wait_event(mpv, 0.05)
                    guard let ev = event?.pointee else { continue }

                    if ev.event_id == MPV_EVENT_SHUTDOWN {
                        break
                    }
                    // Every iteration, not only the timeout branch below:
                    // during playback the property observers deliver an
                    // event many times a second, so the 50 ms timeout almost
                    // never fires and a sampler that rode it alone managed
                    // two samples in 25 s of playback while the bars sat on
                    // the episode still. Both calls are gated by their own
                    // intervals, so this costs a comparison per event.
                    if ev.event_id != MPV_EVENT_NONE, let self, self.isRunning {
                        await self.sampleAmbientIfDue()
                        self.verifyVideoSizeIfDue()
                    }
                    if ev.event_id == MPV_EVENT_NONE {
                        guard let self = self, self.isRunning else {
                            break
                        }
                        // The 50ms idle tick is where the ambient glow's
                        // frame sampling rides: no timer, no second thread on
                        // the handle, and `sampleAmbientFrame` does nothing
                        // until a second has passed.
                        await self.sampleAmbientIfDue()
                        self.verifyVideoSizeIfDue()
                        continue
                    }
                    guard let self = self, self.isRunning else {
                        break
                    }

                    if ev.event_id == MPV_EVENT_LOG_MESSAGE, let data = ev.data {
                        let msg = data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                        // Audio output, and the smoothing filter's own lines (its fallbacks
                        // and the per-file summary) plus filter-chain failures.
                        if let prefix = msg.prefix.map({ String(cString: $0) }),
                           let text = msg.text.map({ String(cString: $0) }),
                           prefix.hasPrefix("ao") || text.contains("smooth_vt")
                            || ((prefix == "vf" || prefix == "af") && msg.log_level.rawValue <= MPV_LOG_LEVEL_WARN.rawValue) {
                            PlayerLog.write("[mpv/\(prefix)] \(text.trimmingCharacters(in: .newlines))")
                        }
                        continue
                    }
                    if ev.event_id == MPV_EVENT_AUDIO_RECONFIG {
                        PlayerLog.write("[libmpv] audio reconfig: ao \(self.stringProperty("current-ao") ?? "-") device \(self.stringProperty("audio-device") ?? "-") time-pos \(self.stringProperty("time-pos") ?? "-")")
                    }
                    if ev.event_id == MPV_EVENT_PLAYBACK_RESTART {
                        self.rearmSizeCheck(after: "restart")
                        #if os(tvOS)
                        await MainActor.run { self.fadeInAfterSeek() }
                        #endif
                    }
                    if ev.event_id == MPV_EVENT_VIDEO_RECONFIG {
                        let gamma = self.stringProperty("video-params/gamma") ?? ""
                        let vw = Int(self.stringProperty("video-params/w") ?? "") ?? 0
                        let vh = Int(self.stringProperty("video-params/h") ?? "") ?? 0
                        let blocked = gamma == "pq" || gamma == "hlg" || vw * vh > 1920 * 1088
                        await MainActor.run {
                            guard blocked != self.smoothBlockedByContent else { return }
                            self.smoothBlockedByContent = blocked
                            if blocked { PlayerLog.write("[smooth] off for this file: \(vw)x\(vh) \(gamma)") }
                            self.applyInterpolation(enabled: self.controller.isSmoothMotionActive)
                        }
                        #if os(tvOS)
                        let fps = Double(self.stringProperty("container-fps") ?? "") ?? 0
                        await MainActor.run { self.matchDisplay(fps: fps, width: vw, height: vh, gamma: gamma) }
                        // What mpv actually draws out, so a log off the box says
                        // whether an HDR file reached the screen as HDR.
                        PlayerLog.write("[display] source \(gamma) \(self.stringProperty("video-params/primaries") ?? "-"), output \(self.stringProperty("video-target-params/gamma") ?? "-") \(self.stringProperty("video-target-params/primaries") ?? "-")")
                        #endif
                        PlayerLog.write(String(format: "[libmpv] video reconfig: out %@x%@ osd %@x%@ time-pos %@", self.stringProperty("video-out-params/dw") ?? "-", self.stringProperty("video-out-params/dh") ?? "-", self.stringProperty("osd-dimensions/w") ?? "-", self.stringProperty("osd-dimensions/h") ?? "-", self.stringProperty("time-pos") ?? "-"))
                        // Read here as well as from the property observer.
                        // `resolveAndPlay` clears the displayed size for every
                        // episode, and mpv only reports `video-out-params`
                        // when the value changes: a sideways episode after a
                        // sideways episode came out 1080x1920 both times, no
                        // report arrived, and the chrome fell back to the
                        // decoder's unrotated 16:9 and laid its opaque bars
                        // over the top and bottom of the turned picture.
                        let w = self.stringProperty("video-out-params/dw").flatMap(Double.init) ?? 0
                        let h = self.stringProperty("video-out-params/dh").flatMap(Double.init) ?? 0
                        if w > 0, h > 0 {
                            await MainActor.run {
                                guard self.controller.videoDisplayWidth != w || self.controller.videoDisplayHeight != h else { return }
                                self.controller.videoDisplayWidth = w
                                self.controller.videoDisplayHeight = h
                            }
                        }
                        continue
                    }

                    if ev.event_id == MPV_EVENT_END_FILE, let data = ev.data {
                        let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                        PlayerLog.write("[libmpv] end-file reason \(end.reason.rawValue) error \(end.error) time-pos \(self.stringProperty("time-pos") ?? "-")")
                        // Never observed before: a URL mpv could not open
                        // (a range server that answered 404, an
                        // undecodable container) ended in no file-loaded
                        // and no error, so `awaitingNewFile` held the
                        // spinner until the opening watchdog's 20s window
                        // or the viewer closed the player.
                        if end.reason == MPV_END_FILE_REASON_ERROR {
                            let text = String(cString: mpv_error_string(end.error))
                            await MainActor.run {
                                self.controller.awaitingNewFile = false
                                self.controller.reportPlaybackFailure("Could not play this stream: \(text).")
                            }
                        } else if end.reason == MPV_END_FILE_REASON_EOF {
                            // `keep-open` makes `eof-reached` the usual
                            // path; this is the fallback for a file mpv
                            // dropped instead of holding, and the report
                            // gate keeps the two from doubling up.
                            await MainActor.run {
                                guard !self.controller.awaitingNewFile else { return }
                                self.controller.handleEndOfFile()
                            }
                        }
                        continue
                    }

                    if ev.event_id == MPV_EVENT_HOOK {
                        let hook = ev.data.assumingMemoryBound(to: mpv_event_hook.self).pointee
                        let remembered = await MainActor.run { self.controller.titleTrackMemory?.audioLang }
                        let preferDub = Self.preferDubSetting()
                        let wanted = { (track: PlayerTrack) in preferDub ? track.isEnglishAudio : track.isJapaneseAudio }
                        let audio = self.trackList().audio
                        let tagged = { (track: PlayerTrack) in
                            (preferDub ? ["en", "eng"] : ["ja", "jpn"]).contains((track.lang ?? "").lowercased())
                        }
                        // Only when `alang` will miss: a remembered pick is put
                        // back at FILE_LOADED, and a tagged track mpv finds itself.
                        if remembered == nil, !audio.contains(where: tagged),
                           let match = audio.first(where: wanted) {
                            PlayerLog.write("[audio] untagged \(match.label) for \(preferDub ? "dub" : "sub"), picked before load")
                            // File-local: before playback `aid` writes the
                            // option, which would pin track N on every later file.
                            mpv_set_property_string(mpv, "file-local-options/aid", match.id)
                        }
                        mpv_hook_continue(mpv, hook.id)
                        continue
                    }

                    if ev.event_id == MPV_EVENT_FILE_LOADED {
                        self.reconfigAttemptsForSize = 0
                        self.verifyVideoSizeIfDue(force: true)
                        // Read here, on the event loop's own thread: these
                        // are blocking property reads that wait on mpv's core
                        // lock, and this is the one thread already allowed to
                        // do that (`trackList` is dispatched off main for the
                        // same reason, because main is what calls it).
                        let chapters = self.readChapters()
                        let duration = self.stringProperty("duration").flatMap(Double.init)
                        let memory = await MainActor.run {
                            self.controller.awaitingNewFile = false
                            self.controller.playbackFailureReported = false
                            self.controller.resetPlayedSpan()
                            // Unconditional, empty list included: a release
                            // without chapters must not inherit the previous
                            // episode's windows.
                            self.controller.setChapters(chapters, duration: duration)
                            return self.controller.titleTrackMemory
                        }
                        // Last writer of `aid`/`sid` for this file, after
                        // mpv's own load-time selection has settled.
                        self.applyTrackMemory(memory)
                        let preferDub = Self.preferDubSetting()
                        let lacks = PlayerTrack.lacksWantedAudio(preferDub: preferDub, audio: self.trackList().audio)
                        await MainActor.run { self.controller.onAudioChecked?(preferDub, lacks) }
                        continue
                    }

                    if ev.event_id == MPV_EVENT_PROPERTY_CHANGE {
                        let prop = ev.data.assumingMemoryBound(to: mpv_event_property.self).pointee
                        guard let name = prop.name.map({ String(cString: $0) }) else { continue }

                        // `awaitingNewFile` is read in the same main-actor
                        // hop as the write it gates. Read in a hop of its
                        // own, `resolveAndPlay` could set it between the
                        // two and the outgoing file's last tick was applied
                        // to the new episode anyway: the bug the gate exists
                        // for. See `PlayerController.awaitingNewFile`.
                        if name == "time-pos", let data = prop.data {
                            let pos = data.assumingMemoryBound(to: Double.self).pointee
                            await MainActor.run {
                                guard !self.controller.awaitingNewFile, self.controller.acceptsPosition(pos) else { return }
                                self.controller.notePlayedPosition(pos)
                                if !self.controller.isScrubbing {
                                    // mpv reports time-pos on every video
                                    // frame and `currentTime` is observed:
                                    // written each time, the bottom bar (time
                                    // label, scrubber, and every button in
                                    // the same body) was rebuilt 24+ times a
                                    // second whenever the controls were up.
                                    // Visible controls cost 12.4 CPU points
                                    // (release, fullscreen, 47.3% up vs 34.9%
                                    // hidden, 2026-09-23), and a `sample`
                                    // put PlayerBottomBar.body at the top of
                                    // the app's own frames. A quarter second
                                    // is finer than the scrubber (about a
                                    // point a second) or the seconds label
                                    // can show, and a seek jumps further and
                                    // lands at once. The exact position still
                                    // goes to `onPositionChange` every time.
                                    if abs(pos - self.controller.currentTime) >= 0.25 {
                                        self.controller.currentTime = pos
                                    }
                                    self.controller.checkIntroStatus()
                                    self.controller.onPositionChange?(pos, self.controller.duration)
                                }
                                // Only on a change: this runs once per video
                                // frame, `@Observable` announces every write,
                                // and `PlayerView` reads it (see
                                // `PlayerController.checkIntroStatus`).
                                if self.controller.isBuffering {
                                    self.controller.isBuffering = false
                                }
                            }
                        } else if name == "eof-reached", let data = prop.data {
                            let reached = data.assumingMemoryBound(to: Int32.self).pointee != 0
                            guard reached else { continue }
                            await MainActor.run {
                                guard !self.controller.awaitingNewFile else { return }
                                self.controller.handleEndOfFile()
                            }
                        } else if name == "seeking", let data = prop.data {
                            let seeking = data.assumingMemoryBound(to: Int32.self).pointee != 0
                            self.isSeeking = seeking
                            guard seeking else { continue }
                            // Late, so a seek into buffered data shows no
                            // spinner; the next time-pos tick clears it.
                            Task { @MainActor [weak self] in
                                try? await Task.sleep(for: .milliseconds(400))
                                guard let self, self.isSeeking else { return }
                                self.controller.isBuffering = true
                            }
                        } else if name == "paused-for-cache", let data = prop.data {
                            let buffering = data.assumingMemoryBound(to: Int32.self).pointee != 0
                            // The property's own edges, not `isBuffering`,
                            // which every time-pos tick also clears. Nothing
                            // logged a stall before: "is there a buffering
                            // problem?" had only the engine's download rate
                            // to go on, never when or how long mpv waited.
                            let now = CACurrentMediaTime()
                            let at = self.stringProperty("time-pos") ?? "-"
                            if buffering, self.cacheStallBegan == nil {
                                self.cacheStallBegan = now
                                PlayerLog.write("[buffer] paused for cache at time-pos \(at)")
                            } else if !buffering, let began = self.cacheStallBegan {
                                self.cacheStallBegan = nil
                                PlayerLog.write(String(format: "[buffer] resumed after %.1fs at time-pos %@", now - began, at))
                                self.rearmSizeCheck(after: "cache resume")
                            }
                            await MainActor.run {
                                self.controller.isBuffering = buffering
                            }
                        } else if name == "hwdec-current" {
                            // mpv announces this far more often than it
                            // changes (every decoder reinit, several a
                            // second around a seek), so only a different
                            // answer is written.
                            let decoder = self.stringProperty("hwdec-current") ?? "no"
                            let codec = self.stringProperty("video-codec") ?? "?"
                            let line = "\(decoder == "no" ? "software" : decoder) (hwdec=\(self.stringProperty("hwdec") ?? "?"), codec=\(codec))"
                            if line != self.lastDecoderLine {
                                self.lastDecoderLine = line
                                PlayerLog.write("[decoder] \(line)")
                            }
                        } else if name == "sub-ass-extradata" {
                            // A plain-text track has no header; the style
                            // then goes through the `sub-*` options and the
                            // script height does not matter.
                            let header = self.stringProperty("sub-ass-extradata")
                            let height = header.map(SubtitleStyle.playResY(fromHeader:)) ?? 360
                            // Two files can share a height and not their
                            // style names; the first file's names would
                            // miss every dialogue line of the second.
                            let found = header.map(SubtitleStyle.dialogueStyles(fromHeader:)) ?? []
                            let styles = found.isEmpty ? ["Default"] : found
                            // Every time, not only on a new header: a switch
                            // to an image track has no header at all, and
                            // `sub-pos` has to follow it.
                            self.scriptHeight = height
                            self.dialogueStyles = styles
                            self.setSubtitleStyle(SubtitleStyle.current)
                        } else if name == "demuxer-cache-state" {
                            // mpv fires this on every cache write, tens of
                            // times a second while a swarm delivers; the bar
                            // cannot show a difference finer than this.
                            let now = CACurrentMediaTime()
                            if now - self.lastCacheStateRead >= 0.5 {
                                self.lastCacheStateRead = now
                                let ranges = self.cachedSeekableRanges()
                                await MainActor.run {
                                    // `@Observable` notifies on an equal
                                    // assignment too, so every half-second
                                    // read that matched the last one was a
                                    // seek-bar rebuild for nothing.
                                    guard self.controller.mpvBufferedRanges != ranges else { return }
                                    self.controller.mpvBufferedRanges = ranges
                                }
                            }
                        } else if name == "cache-buffering-state", let data = prop.data {
                            let percent = Int(data.assumingMemoryBound(to: Int64.self).pointee)
                            await MainActor.run {
                                self.controller.bufferingPercent = percent
                            }
                        } else if name == "duration", let data = prop.data {
                            let dur = data.assumingMemoryBound(to: Double.self).pointee
                            await MainActor.run {
                                guard !self.controller.awaitingNewFile else { return }
                                self.controller.duration = dur
                                self.controller.onPositionChange?(self.controller.currentTime, dur)
                            }
                        } else if name == "video-out-params/dw" || name == "video-out-params/dh", prop.data != nil {
                            // Both read now, as one pair, whichever of the two
                            // fired. mpv reports them as two events, and between
                            // them the aspect was the new width over the old
                            // height: the letterbox gap recomputed from that and
                            // the controls' scrim jumped onto the picture for a
                            // frame ("de fade springt omhoog", a tester's words).
                            let w = self.stringProperty("video-out-params/dw").flatMap(Double.init) ?? 0
                            let h = self.stringProperty("video-out-params/dh").flatMap(Double.init) ?? 0
                            if w > 0, h > 0 {
                                await MainActor.run {
                                    self.controller.videoDisplayWidth = w
                                    self.controller.videoDisplayHeight = h
                                }
                            }
                        } else if name == "video-params/dw", let data = prop.data {
                            let w = data.assumingMemoryBound(to: Int64.self).pointee
                            await MainActor.run { self.controller.decodedDisplayWidth = Double(w) }
                        } else if name == "video-params/dh", let data = prop.data {
                            let h = data.assumingMemoryBound(to: Int64.self).pointee
                            await MainActor.run { self.controller.decodedDisplayHeight = Double(h) }
                        } else if name == "pause", let data = prop.data {
                            let paused = data.assumingMemoryBound(to: Int32.self).pointee != 0
                            await MainActor.run {
                                // Before the gate: this mirrors mpv, not
                                // the controller.
                                self.lastPausedWritten = paused
                                guard !self.controller.awaitingNewFile else { return }
                                self.controller.isPlaying = !paused
                                if paused {
                                    self.controller.onPositionChange?(self.controller.currentTime, self.controller.duration)
                                }
                            }
                        }
                    }
                }
                // The loop no longer destroys anything here — see `stop()`
                // for why. It only signals that it is done touching `mpv`.
                eventLoopStopped.signal()
            }
        }

        @MainActor
        func stop() {
            guard isRunning else { return }
            isRunning = false
            frameStatsTimer?.cancel()
            frameStatsTimer = nil
            stallWatchdog?.cancel()
            stallWatchdog = nil
            #if os(tvOS)
            let window = displayMatchedWindow
            Task { @MainActor in window?.avDisplayManager.preferredDisplayCriteria = nil }
            if let resumeObserver { NotificationCenter.default.removeObserver(resumeObserver) }
            resumeObserver = nil
            modeSwitchObservers.forEach(NotificationCenter.default.removeObserver)
            modeSwitchObservers = []
            heldForModeSwitch = false
            #endif
            controller.onSeek = nil
            controller.onSetPause = nil
            controller.onSelectAudioLanguage = nil
            controller.onFetchTracks = nil
            controller.onFetchMpvDetails = nil
            controller.onSelectAudioTrack = nil
            controller.onSelectSubtitleTrack = nil
            controller.onSetVolume = nil
            controller.onSetMuted = nil
            controller.onSetSpeed = nil
            controller.onAudioFilterChanged = nil
            controller.onSetVideoEnabled = nil
            controller.onReadProperty = nil
            controller.onSetSubtitleScale = nil
            controller.onCycleSideways = nil
            controller.sidewaysState = 0
            controller.onSetFillScreen = nil
            controller.onSetPanscan = nil
            controller.onLiftSubtitles = nil
            controller.isFillingScreen = false
            sidewaysSavedHwdec = nil
            lastLoadedURL = nil
            pendingStreamURL = nil
            lastAnime4KState = nil
            lastInterpolationState = nil
            lastPausedWritten = nil
            controller.isBuffering = false
            controller.bufferingPercent = nil
            controller.mpvBufferedRanges = []
            controller.torrentBufferedFractions = []
            controller.onPlaybackStopped?()

            // The event-loop task (`startEventLoop`) polls `mpv` on its own
            // thread and used to `mpv_destroy` it independently once it
            // noticed `isRunning` go false, immediately above — a second
            // thread able to touch `mpv`/the render context at the same moment this
            // function does, with nothing ordering the two. Waiting here for
            // that task to signal it's done fixed the resulting crash, but
            // `stop()` runs synchronously on the main thread (SwiftUI calls
            // it directly from `dismantleNSView`), and blocking the main
            // thread for the wait's full ~50ms window stalled whatever
            // Core Animation transaction was mid-flight at the same
            // moment — the player's own `.transition(.opacity)` fade-out,
            // almost always racing the native fullscreen-exit animation this
            // same state change triggers. The visible result was the last
            // composited frame (controls, gradient scrim, whatever was on
            // screen) freezing in place instead of clearing. So the wait
            // still has to happen before anything touches mpv again, but off
            // the thread that owns the transaction, not on it.
            let eventLoopStopped = eventLoopStopped
            // `OpaquePointer` isn't `Sendable`, so it can't cross into the
            // `@Sendable` closure below directly — boxed the same way the
            // rest of this file already hands mpv handles to a detached
            // task (see `startEventLoop`), except that closure gets away
            // without a box because its capture list is inferred, not a
            // plain `DispatchQueue.global().async` closure's stricter one.
            handleLock.lock()
            let handle = UnsafeSendableBox(self.mpv)
            self.mpv = nil
            handleLock.unlock()
            // Plain GCD, not a Swift `Task`: `DispatchSemaphore.wait()` is a
            // real thread block, and Swift's concurrency checker refuses to
            // compile it inside an `async` closure (blocking a cooperative
            // thread-pool thread can starve the pool) — a plain dispatch
            // queue thread has no such rule.
            DispatchQueue.global(qos: .userInitiated).async {
                eventLoopStopped.wait()
                if let mpv = handle.value {
                    mpv_destroy(mpv)
                }
            }
        }
    }
}

#if os(macOS)
extension MpvSurface: NSViewRepresentable {
    public func makeNSView(context: Context) -> MpvHostView {
        makeHostView(coordinator: context.coordinator)
    }

    public func updateNSView(_ nsView: MpvHostView, context: Context) {
        updateHostView(nsView, coordinator: context.coordinator)
    }

    public static func dismantleNSView(_ nsView: MpvHostView, coordinator: Coordinator) {
        // The other half of "surface attached". A remount stops mpv and
        // reopens the stream at the stored resume point, and a log with the
        // attach but not the teardown cannot say whether the player was
        // rebuilt or merely restarted: an owner report of the picture drawn
        // at the old size in the corner had one attach mid-episode and no
        // way to tell what had unmounted the view.
        PlayerLog.write("[libmpv] surface dismantled")
        coordinator.stop()
    }
}
#else
extension MpvSurface: UIViewRepresentable {
    public func makeUIView(context: Context) -> MpvHostView {
        makeHostView(coordinator: context.coordinator)
    }

    public func updateUIView(_ uiView: MpvHostView, context: Context) {
        updateHostView(uiView, coordinator: context.coordinator)
    }

    public static func dismantleUIView(_ uiView: MpvHostView, coordinator: Coordinator) {
        coordinator.stop()
    }
}
#endif
