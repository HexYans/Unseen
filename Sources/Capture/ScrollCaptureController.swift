import AppKit
import ApplicationServices
import CoreGraphics

/// Opt-in per-frame timing for a live scrolling capture.
///
///     UNSEEN_SCROLL_PERF=1
///
/// One line per sample plus one per viewfinder draw; used to compare builds on
/// the same page instead of guessing where the frame time goes.
enum ScrollPerf {
    nonisolated static let enabled =
        ProcessInfo.processInfo.environment["UNSEEN_SCROLL_PERF"] == "1"

    nonisolated static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        print("scroll-perf: \(message())")
    }
}

/// Serial, off-main executor for one live session's pixel work.
///
/// Sampling every 0.1 s while the page is being scrolled means the stitcher
/// runs while the compositor is busy. Doing it on the main actor — as the
/// first implementation did — turns every sample into a 5–60 ms stall that
/// grows with the stitched length. Everything heavy (frame rasterisation,
/// overlap search, band composition, the final full compose) happens here, on
/// one serial queue, and only the finished `ScrollPreviewFrame` crosses back.
final class ScrollStitchWorker: @unchecked Sendable {
    struct Step: Sendable {
        let outcome: ScrollAutoStitcher.Outcome
        let frame: ScrollPreviewFrame?
        let height: Int
        let grew: Bool
        let frameCount: Int
        let lastOverlap: Int
        /// Time spent inside the overlap search + append, milliseconds.
        let stitchMilliseconds: Double
        /// Time spent composing the viewfinder band, milliseconds.
        let bandMilliseconds: Double
        var reachedHeightLimit = false
    }

    private let queue = DispatchQueue(
        label: "com.hexyans.unseen.scroll-stitch",
        qos: .userInitiated
    )
    private var stitcher = ScrollAutoStitcher()
    private var bandSize = CGSize(width: 240, height: 1200)

    private var preview: ScrollPreviewFrame?

    func setBandSize(_ size: CGSize) {
        queue.async {
            if self.bandSize != size {
                self.bandSize = size
                self.preview = nil
            }
        }
    }

    func process(_ image: CGImage) async -> Step {
        await withCheckedContinuation { continuation in
            queue.async {
                let stitchStart = Date()
                let outcome = self.stitcher.consume(image)
                let stitchEnd = Date()
                switch outcome {
                case .first, .appended:
                    self.preview = self.stitcher.makePreview(size: self.bandSize)
                case .stationary, .retraced, .rejected:
                    if self.preview == nil { self.preview = self.stitcher.makePreview(size: self.bandSize) }
                }
                let bandEnd = Date()
                continuation.resume(returning: Step(
                    outcome: outcome,
                    frame: self.preview,
                    height: self.stitcher.height,
                    grew: self.stitcher.grew,
                    frameCount: self.stitcher.frameCount,
                    lastOverlap: self.stitcher.lastOverlap,
                    stitchMilliseconds: stitchEnd.timeIntervalSince(stitchStart) * 1000,
                    bandMilliseconds: bandEnd.timeIntervalSince(stitchEnd) * 1000,
                    reachedHeightLimit: self.stitcher.reachedHeightLimit
                ))
            }
        }
    }

    func composedImage() async -> CGImage? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.stitcher.image) }
        }
    }
}

/// Wake the sampler for a wheel gesture, its last settled frame, or changes
/// driven without a wheel (keys, animations, programmatic scroll).
@MainActor
final class ScrollSamplingSchedule {
    private let heartbeat: Timer
    private let tail: Timer
    private let tick: @MainActor () -> Void
    private var lastWheelRead: ContinuousClock.Instant?

    init(interval: TimeInterval, tick: @escaping @MainActor () -> Void) {
        self.tick = tick
        heartbeat = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
        tail = Timer(timeInterval: 0.06, repeats: true) { timer in
            timer.fireDate = .distantFuture
            MainActor.assumeIsolated { tick() }
        }
        tail.fireDate = .distantFuture
        RunLoop.main.add(heartbeat, forMode: .common)
        RunLoop.main.add(tail, forMode: .common)
        tick()
    }

    func wheelMoved() {
        guard heartbeat.isValid else { return }
        let now = ContinuousClock.now
        if lastWheelRead.map({ now - $0 >= .milliseconds(50) }) ?? true {
            lastWheelRead = now
            tick()
        }
        tail.fireDate = Date(timeIntervalSinceNow: 0.06)
    }

    func stop() {
        heartbeat.invalidate()
        tail.invalidate()
    }
}

/// Intermediate display updates keep fast gestures continuous. Charge at most one
/// growing frame per configured sampling interval so faster previews preserve the
/// user's capture-length budget. Idle time never consumes frames.
struct ScrollFrameBudget {
    private var nextCheckpoint: ContinuousClock.Instant?
    private(set) var frames = 1

    mutating func recordGrowth(at time: ContinuousClock.Instant, interval: TimeInterval) {
        if let nextCheckpoint, time < nextCheckpoint { return }
        frames += 1
        nextCheckpoint = time + .seconds(interval)
    }
}

/// Samples the selection while manual scroll events reach the page natively.
/// Only auto scroll interprets a pause as the end of the page.
@MainActor
final class ScrollCaptureController {
    nonisolated static let maximumFrames = 400
    nonisolated static let defaultInterval: TimeInterval = 0.35
    nonisolated static let autoStillnessLimit: TimeInterval = 0.9
    /// Consecutive **unchanged** frames required on top of the time window. The
    /// clock can run while nothing is being sampled; three samples of a
    /// pixel-identical page are what makes "still" an observation rather than
    /// an absence. (Rejected frames do not count — see `captureFrame`.)
    nonisolated static let stillnessFrames = 3
    nonisolated static let wheelInterval: Duration = .milliseconds(16)

    /// The sampled rectangle in global AppKit points. Mutable: the overlay's
    /// handles stay live, and a resize restarts the stitch for the new box.
    private(set) var region: CGRect
    let screen: NSScreen
    let interval: TimeInterval
    let includeCursor: Bool
    /// 设置 → 滚图 → 自动结束. Bounded below so one tick cannot produce an
    /// accidental one-frame session.
    let maxFrames: Int
    /// 辅助功能权限 is required to post wheel events for the opt-in auto scroll
    /// Manual scrolling goes directly to the page without this permission.
    private let autoScrollPermission: Bool?
    var canAutoScroll: Bool { autoScrollPermission ?? CGPreflightPostEventAccess() }

    var frameCount: Int { sampledFrameCount }
    private(set) var isRunning = false
    /// Final stitched image, kept for the self test and for the preview.
    private(set) var stitchedImage: CGImage?
    /// Whether the opt-in auto scroll is currently posting wheel events.
    private(set) var isAutoScrolling = false
    /// Pointer position at the last auto-scroll tick. A real move means the user
    /// reached for the controls, so the drive lets go instead of fighting them.
    private var lastAutoScrollPointer: CGPoint?
    private var wheelTask: Task<Void, Never>?
    private var wheelPixelsSinceSample = 0
    /// True while the stopped session is composing its final image.
    ///
    /// Sampling is already over (`isRunning == false`) but no image exists yet,
    /// so a Return / 完成 pressed in this window must wait for the compose
    /// instead of concluding that there is nothing to deliver.
    private(set) var isComposing = false
    /// The application that owns the window under the region's centre. Every
    /// wheel event is posted to it, because the overlay is the key window.
    private(set) var targetPID: pid_t?
    /// Windows pinned in front of the page that overlap the region (translate
    /// bubbles, floating cards). They are left out of every sample so they
    /// cannot defeat the overlap search.
    private(set) var auxiliaryWindowIDs: [CGWindowID] = []

    var onFinish: ((CGImage, CGFloat, Int) -> Void)?
    var onCancel: ((String?) -> Void)?
    var onHint: ((String?) -> Void)?
    /// One report per sample: the viewfinder band (nil before the first
    /// frame), whether the page has grown, and whether Auto Scroll is on.
    var onUpdate: ((ScrollPreviewFrame?, Bool, Bool) -> Void)?
    /// Ask the overlay to become mouse-transparent (or interactive again).
    /// While it is transparent the wheel reaches the page; the viewfinder has
    /// its own window and remains clickable.
    var onPassthrough: ((Bool) -> Void)?
    /// Every sampled frame, exactly as captured, together with what the
    /// stitcher decided about it. Used by the probe that diffs two builds; the
    /// shipping path leaves it nil.
    var onFrame: ((CGImage, ScrollAutoStitcher.Outcome, Int) -> Void)?

    /// All pixel work lives here; the main actor only receives finished bands.
    private var worker = ScrollStitchWorker()
    typealias FrameReader = @MainActor () async throws -> CGImage
    typealias PrepareReader = @MainActor (CGRect, NSScreen, Bool, Set<CGWindowID>) async throws -> FrameReader

    private let prepareReader: PrepareReader?
    private var frameSignal: AsyncStream<Void>.Continuation?
    private var readFrame: FrameReader?
    private var generation = UUID()
    private var rejectedFrames = 0
    private var autoStartPending = false
    private var awaitingResumedViewport = false
    private static let preparingHint = "正在准备首帧…"
    private var hint: String? {
        didSet { if hint != oldValue { onHint?(hint) } }
    }
    /// Pixel bounds for the preview on the overlay's display.
    private var previewBandSize = CGSize(width: 240, height: 1200)
    private var sampledFrameCount = 0
    /// Accumulated length of the stitch, in pixels. Readable so a run can be
    /// compared frame by frame (probe ledger) instead of only at the end.
    private(set) var stitchedHeight = 0
    private var pageGrew = false
    private var reachedHeightLimit = false
    /// Frames that contributed new rows, for the stop policy. Readable so a
    /// probe ledger can show "it really did append more" after a pause.
    private(set) var appendedFrameCount = 0
    private var frameBudget = ScrollFrameBudget()
    /// Consecutive samples that were pixel-identical to what was already
    /// stitched. A rejected frame (size mismatch, capture hiccup) resets it:
    /// it is not evidence that the page stopped.
    private(set) var stationaryStreak = 0
    /// Last band, so Auto Scroll toggles can re-report without a new sample.
    private var lastFrame: ScrollPreviewFrame?
    private var task: Task<Void, Never>?
    private var schedule: ScrollSamplingSchedule?
    private var localWheelMonitor: Any?
    private var globalWheelMonitor: Any?
    private var consecutiveFailures = 0
    private var stopReason: StopReason?
    private var lastMotionAt = Date()

    enum StopReason: Equatable {
        case user
        case bottomReached
        case frameLimit
        case heightLimit
        case captureInterrupted
    }

    init(
        region: CGRect,
        screen: NSScreen,
        interval: TimeInterval = ScrollCaptureController.defaultInterval,
        includeCursor: Bool = false,
        maxFrames: Int = ScrollCaptureController.maximumFrames,
        canAutoScroll: Bool? = nil,
        prepareReader: PrepareReader? = nil
    ) {
        self.region = region
        self.screen = screen
        self.interval = max(0.05, interval)
        self.includeCursor = includeCursor
        self.maxFrames = max(20, maxFrames)
        self.autoScrollPermission = canAutoScroll
        self.prepareReader = prepareReader
    }

    // MARK: - Stop policy (pure, testable)

    /// How the page is moving, which decides how long "still" has to last.
    enum ScrollDrive: Equatable {
        /// The user's own trackpad. Pauses are normal: reading, thinking,
        /// re-aiming. Ending here is what ate the rest of a long page.
        case manual
        /// The opt-in Auto Scroll. It posts a wheel every tick, so a page that
        /// stops moving has reached its end.
        case auto
    }

    nonisolated static func shouldAutoFinish(
        appendedFrames: Int,
        stationaryFrames: Int,
        drive: ScrollDrive,
        secondsSinceGrowth: TimeInterval
    ) -> Bool {
        drive == .auto && appendedFrames > 0 && stationaryFrames >= stillnessFrames
            && secondsSinceGrowth >= autoStillnessLimit
    }

    // MARK: - Event recipe (pure, testable)

    /// iShot starts with ten 1-pixel pulses and then sends 5 pixels every 16 ms.
    nonisolated static func autoScrollStep(pulse: Int) -> Int32 {
        pulse < 10 ? 1 : 5
    }

    nonisolated static func wheelPoint(region: CGRect, primaryScreenMaxY: CGFloat) -> CGPoint {
        let lowerInset = max(min(1, region.height / 2), min(region.height * 0.28, region.height / 2 - 24))
        return CGPoint(x: region.midX, y: primaryScreenMaxY - region.minY - lowerInset)
    }

    /// AppKit's global bottom-left point → Quartz's top-left point. The scroll
    /// event must carry the region centre, otherwise the preview pod's own
    /// position would receive the wheel.
    nonisolated static func pointerPoint(region: CGRect, primaryScreenMaxY: CGFloat) -> CGPoint {
        CGPoint(x: region.midX, y: primaryScreenMaxY - region.midY)
    }

    /// Whether the pointer moved far enough that the user is clearly reaching for
    /// something (the viewfinder's 停止 button) rather than nudging the page.
    /// Auto scroll releases on this instead of fighting the hand.
    nonisolated static func pointerMoved(
        from previous: CGPoint,
        to current: CGPoint,
        threshold: CGFloat = 2
    ) -> Bool {
        hypot(current.x - previous.x, current.y - previous.y) > threshold
    }

    /// The wheel event shape iShot posts: pixel units, one axis, negative =
    /// content scrolls down.
    nonisolated static func wheelEvent(step: Int32, at point: CGPoint) -> CGEvent? {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -step,
            wheel2: 0,
            wheel3: 0
        ) else { return nil }
        event.location = point
        return event
    }

    /// The topmost normal window under a Quartz point: its owner and its id.
    nonisolated static func targetWindow(
        in windowInfo: [[String: Any]],
        point: CGPoint,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        capturableOwnWindows: Set<Int> = []
    ) -> (pid: pid_t, windowID: CGWindowID)? {
        for info in windowInfo {
            guard
                let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                layer == 0,
                let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary),
                bounds.contains(point)
            else { continue }
            let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            guard !OwnWindowCapture.isCaptureChrome(windowNumber: number, ownerPID: owner,
                                                   ownPID: ownPID, capturable: capturableOwnWindows) else { continue }
            return (owner, number)
        }
        return nil
    }

    /// Pick the application that owns the topmost normal window under the
    /// region's centre. The capture overlay itself is a normal window of our
    /// own process, so it is skipped by PID.
    nonisolated static func targetPID(
        in windowInfo: [[String: Any]],
        point: CGPoint,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> pid_t? {
        targetWindow(in: windowInfo, point: point, ownPID: ownPID)?.pid
    }

    /// Windows that sit **in front of** the page and overlap the region.
    ///
    /// A page can keep auxiliary windows pinned above itself — a translate
    /// bubble, a floating "what's new" card, a detached toolbar. They do not
    /// scroll with the page, so every candidate overlap disagrees on their rows
    /// and the session concludes the window does not scroll. Leaving them out
    /// of the capture removes the problem at the source, without touching the
    /// matcher.
    ///
    /// `windowInfo` is the front-to-back list from the window server and
    /// `region` is the Quartz (top-left) rectangle being captured.
    nonisolated static func auxiliaryWindows(
        in windowInfo: [[String: Any]],
        above pageWindowID: CGWindowID,
        region: CGRect,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        capturableOwnWindows: Set<Int> = []
    ) -> [CGWindowID] {
        var result: [CGWindowID] = []
        for info in windowInfo {
            guard
                let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                layer == 0,
                let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary)
            else { continue }
            if number == pageWindowID { break }
            // Capture chrome is already excluded. Treat a visible main window
            // overlapping another page like any other content window.
            guard !OwnWindowCapture.isCaptureChrome(windowNumber: number, ownerPID: owner,
                                                   ownPID: ownPID, capturable: capturableOwnWindows) else { continue }
            if bounds.intersects(region) { result.append(number) }
        }
        return result
    }

    /// Live window-server lookup for `targetPID(in:point:ownPID:)`.
    nonisolated static func resolveTargetPID(
        region: CGRect,
        primaryScreenMaxY: CGFloat,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> pid_t? {
        resolveTarget(region: region, primaryScreenMaxY: primaryScreenMaxY, ownPID: ownPID)?.pid
    }

    /// The live page window plus the auxiliary windows in front of it.
    nonisolated static func resolveTarget(
        region: CGRect,
        primaryScreenMaxY: CGFloat,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        capturableOwnWindows: Set<Int> = []
    ) -> (pid: pid_t, windowID: CGWindowID, auxiliary: [CGWindowID])? {
        let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        let point = pointerPoint(region: region, primaryScreenMaxY: primaryScreenMaxY)
        guard let target = targetWindow(in: raw, point: point, ownPID: ownPID, capturableOwnWindows: capturableOwnWindows) else {
            return nil
        }
        // Quartz top-left rectangle for the window-server bounds test.
        let quartzRegion = CGRect(
            x: region.minX,
            y: primaryScreenMaxY - region.maxY,
            width: region.width,
            height: region.height
        )
        let auxiliary = auxiliaryWindows(
            in: raw,
            above: target.windowID,
            region: quartzRegion,
            ownPID: ownPID,
            capturableOwnWindows: capturableOwnWindows
        )
        return (target.pid, target.windowID, auxiliary)
    }

    private func primaryScreenMaxY() -> CGFloat {
        NSScreen.screens.first?.frame.maxY
            ?? NSScreen.main?.frame.maxY
            ?? screen.frame.maxY
    }

    private func resolveTarget() {
        let target = Self.resolveTarget(
            region: region,
            primaryScreenMaxY: primaryScreenMaxY(),
            capturableOwnWindows: OwnWindowCapture.capturableWindowNumbers
        )
        targetPID = target?.pid
        auxiliaryWindowIDs = target?.auxiliary ?? []
        DebugLog.log(
            "scroll: target pid=\(targetPID.map(String.init) ?? "nil") "
                + "aux=\(auxiliaryWindowIDs) region=\(NSStringFromRect(region))"
        )
    }

    /// HID routing preserves native app hit-testing for scroll views in browsers
    /// and restores the pointer to the controls after posting at the region.
    private func post(_ event: CGEvent) {
        let saved = NSEvent.mouseLocation
        event.post(tap: .cghidEventTap)
        CGWarpMouseCursorPosition(CGPoint(
            x: saved.x,
            y: primaryScreenMaxY() - saved.y
        ))
    }

    /// A wheel that somehow still landed on the overlay.
    ///
    /// The session turns the panels click-through for its whole life (see
    /// `start()`), so in the shipping path nothing here should ever run. It is
    /// kept as a repair, not as the mechanism: re-assert transparency and let
    /// the *next* wheel through.
    ///
    /// The previous implementation re-posted the event at the HID tap here.
    /// That re-post is delivered to the same key window it came from, so every
    /// forwarded event produced another one 20 ms later — a self-sustaining
    /// loop (measured: 799 wheel deliveries for 16 physical ones) in which the
    /// page received almost nothing.
    func forwardWheel(_ event: NSEvent) {
        guard isRunning, stitchedHeight > 0, !awaitingResumedViewport else { return }
        onPassthrough?(true)
        DebugLog.log(
            "scroll: wheel still hit the overlay (delta=\(event.scrollingDeltaY)) "
                + "— re-asserting click-through"
        )
    }

    /// Preserve the phase, precision and momentum of the first wheel event that
    /// hits the central button. Its small window becomes transparent for the
    /// rest of the gesture. A stamped event cannot be forwarded a second time.
    nonisolated static func retargetControlWheel(_ event: CGEvent, to point: CGPoint) -> CGEvent? {
        let forwarded: Int64 = 0x554E53435748
        guard event.type == .scrollWheel, event.getIntegerValueField(.eventSourceUserData) != forwarded,
              let copy = event.copy() else { return nil }
        copy.location = point
        copy.setIntegerValueField(.eventSourceUserData, value: forwarded)
        return copy
    }

    func forwardControlWheel(_ event: NSEvent) {
        guard isRunning, stitchedHeight > 0, !awaitingResumedViewport, targetPID != nil, canAutoScroll,
              let cg = event.cgEvent,
              let copy = Self.retargetControlWheel(cg, to: Self.wheelPoint(region: region, primaryScreenMaxY: primaryScreenMaxY()))
        else { return }
        post(copy)
    }

    private func postScrollStep(_ distance: Int32) {
        guard isAutoScrolling, isRunning, stitchedHeight > 0 else { return }

        // Moving the pointer stops auto scroll. The old behaviour posted at a
        // fixed location *and* moved the cursor there, so "reach for 停止" was
        // impossible; this turns any deliberate move into the pause gesture.
        let mouse = NSEvent.mouseLocation
        if let last = lastAutoScrollPointer,
           Self.pointerMoved(from: last, to: mouse) {
            DebugLog.log("scroll: auto scroll released by pointer movement")
            stopAutoScroll()
            return
        }
        lastAutoScrollPointer = mouse

        let point = Self.wheelPoint(
            region: region,
            primaryScreenMaxY: primaryScreenMaxY()
        )
        // A slow or interrupted capture must not let the independent wheel run
        // several viewports ahead of the last sample.
        let remaining = max(1, Int(region.height / 3)) - wheelPixelsSinceSample
        guard consecutiveFailures == 0, rejectedFrames == 0, remaining > 0 else { return }
        let step = min(distance, Int32(remaining))
        guard let event = Self.wheelEvent(step: step, at: point) else { return }
        wheelPixelsSinceSample += Int(step)
        post(event)
        schedule?.wheelMoved()
    }

    // MARK: - Lifecycle

    /// The whole stitch, composed on the stitch queue. Used by 拷贝, which is
    /// a one-off action rather than a per-sample update.
    func snapshot() async -> CGImage? {
        await worker.composedImage()
    }

    /// Update preview resolution when the selection or display scale changes.
    func setPreviewBandSize(_ size: CGSize) {
        guard size.width >= 16, size.height >= 16, size != previewBandSize else { return }
        previewBandSize = size
        worker.setBandSize(size)
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        resetSamplingState()
        isAutoScrolling = false
        isComposing = false
        resolveTarget()
        // Keep the page covered until the sampler owns the original viewport.
        // A wheel during ScreenCaptureKit discovery must not skip its first rows.
        hint = Self.preparingHint
        onUpdate?(nil, false, false)
        DebugLog.log(
            "scroll: start region=\(NSStringFromRect(region)) interval=\(interval) "
                + "autoScrollAvailable=\(canAutoScroll) "
                + "wheel=1…5px/16ms "
                + "autoStill=\(Self.autoStillnessLimit)s"
        )
        startSamplingLoop()
    }

    /// Whether a finished session can pick the page up again. The two ceilings
    /// are terminal: there is no room left to append, so offering 继续 would be
    /// a button that cannot keep its promise.
    var canResume: Bool {
        guard !isRunning, sampledFrameCount > 0 else { return false }
        guard let stopReason else { return false }
        switch stopReason {
        case .user, .bottomReached, .captureInterrupted:
            return frameBudget.frames < maxFrames
                && !reachedHeightLimit && stitchedHeight < ScrollStitcher.maximumOutputHeight
        case .frameLimit, .heightLimit:
            return false
        }
    }

    /// Continue the same stitch after the session ended — the "I stopped too
    /// early" case.
    ///
    /// The accumulated rows are kept. The first resumed sample is matched
    /// against them exactly like any other sample: a page that has not moved
    /// resolves to a full overlap, and a page that was scrolled while the card
    /// was finished still overlaps as long as it moved less than one screen.
    /// The stop clock restarts, so a resume is never immediately finished by the
    /// stillness it just reset.
    func resume() {
        guard canResume else { return }
        generation = UUID()
        readFrame = nil
        hint = Self.preparingHint
        awaitingResumedViewport = true
        rejectedFrames = 0
        isRunning = true
        stopReason = nil
        consecutiveFailures = 0
        stationaryStreak = 0
        isAutoScrolling = false
        isComposing = false
        lastMotionAt = Date()
        resolveTarget()
        // Re-establish capture at the current position before allowing another
        // flick. ScreenCaptureKit may need a new display filter after editing.
        onUpdate?(lastFrame, pageGrew, false)
        DebugLog.log(
            "scroll: resume frames=\(sampledFrameCount) height=\(stitchedHeight) "
                + "appended=\(appendedFrameCount) target="
                + "\(targetPID.map(String.init) ?? "nil")"
        )
        startSamplingLoop()
    }

    private func startSamplingLoop() {
        stopSamplingTriggers()
        let session = generation
        let (signals, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        frameSignal = signal
        schedule = ScrollSamplingSchedule(interval: interval) { signal.yield(()) }
        // The target app receives manual wheel input directly. Observe it to
        // capture a quick flick promptly and re-read after the compositor settles.
        // The timer remains the fallback for keyboard/programmatic scrolling.
        let observe: @MainActor (NSEvent) -> Void = { [weak self] event in
            guard let self, generation == session, isRunning, stitchedHeight > 0,
                  event.scrollingDeltaY != 0, isAutoScrolling || region.contains(NSEvent.mouseLocation) else { return }
            schedule?.wheelMoved()
        }
        localWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            MainActor.assumeIsolated { observe(event) }
            return event
        }
        globalWheelMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { event in
            MainActor.assumeIsolated { observe(event) }
        }
        task = Task { @MainActor [weak self] in
            for await _ in signals {
                guard !Task.isCancelled, let self, self.isRunning, self.generation == session else { return }
                await self.captureFrame(session: session)
                guard self.isRunning, self.generation == session, !Task.isCancelled else { return }

                if self.frameBudget.frames >= self.maxFrames {
                    self.finish(reason: .frameLimit)
                    return
                }
                if self.reachedHeightLimit || self.stitchedHeight >= ScrollStitcher.maximumOutputHeight {
                    self.finish(reason: .heightLimit)
                    return
                }
                let still = Date().timeIntervalSince(self.lastMotionAt)
                let drive: ScrollCaptureController.ScrollDrive =
                    self.isAutoScrolling ? .auto : .manual
                if Self.shouldAutoFinish(
                    appendedFrames: self.appendedFrameCount,
                    stationaryFrames: self.stationaryStreak,
                    drive: drive,
                    secondsSinceGrowth: still
                ) {
                    DebugLog.log(
                        String(
                            format: "scroll: still %.2fs over %d frame(s) after %d appended "
                                + "→ bottom reached (%@)",
                            still,
                            self.stationaryStreak,
                            self.appendedFrameCount,
                            drive == .auto ? "auto" : "manual"
                        )
                    )
                    self.finish(reason: .bottomReached)
                    return
                }
                if self.isAutoScrolling, self.sampledFrameCount > 0 {
                    if !self.pageGrew, self.stationaryStreak >= Self.stillnessFrames,
                       still >= max(2, self.interval * 4) {
                        self.stopAutoScroll()
                        self.hint = "页面未移动，请在选区内手动滚动。"
                    }
                }
            }
        }
    }

    private func stopSamplingTriggers() {
        frameSignal?.finish()
        frameSignal = nil
        schedule?.stop()
        schedule = nil
        if let localWheelMonitor { NSEvent.removeMonitor(localWheelMonitor) }
        if let globalWheelMonitor { NSEvent.removeMonitor(globalWheelMonitor) }
        localWheelMonitor = nil
        globalWheelMonitor = nil
    }

    /// The overlay's handles moved or resized the box. The old rows were
    /// captured at a different origin/width, so keeping them would produce a
    /// seam; the stitch starts over while the session keeps running.
    func updateRegion(_ rect: CGRect) {
        let pixel = SelectionBorderView.minimumSide(forScale: screen.backingScaleFactor)
        guard isRunning, rect != region, rect.width >= pixel, rect.height >= pixel else { return }
        let continueAuto = isAutoScrolling || autoStartPending
        if stitchedHeight > 0 { onPassthrough?(false) }
        region = rect
        task?.cancel()
        resetSamplingState()
        resolveTarget()
        isAutoScrolling = false
        autoStartPending = continueAuto
        hint = Self.preparingHint
        onUpdate?(nil, false, false)
        startSamplingLoop()
        DebugLog.log("scroll: region changed → \(NSStringFromRect(rect)), stitch restarted")
    }

    private func resetSamplingState() {
        generation = UUID()
        autoStartPending = false
        awaitingResumedViewport = false
        readFrame = nil
        worker = ScrollStitchWorker()
        worker.setBandSize(previewBandSize)
        sampledFrameCount = 0
        stitchedHeight = 0
        stitchedImage = nil
        pageGrew = false
        reachedHeightLimit = false
        appendedFrameCount = 0
        frameBudget = ScrollFrameBudget()
        stationaryStreak = 0
        rejectedFrames = 0
        consecutiveFailures = 0
        lastFrame = nil
        stopReason = nil
        hint = nil
        lastMotionAt = Date()
    }

    /// Start posting wheel events for the page, iShot's "Auto Scroll".
    func startAutoScroll() {
        guard isRunning, !isAutoScrolling else { return }
        guard canAutoScroll else {
            hint = "自动滚动需辅助功能权限，可手动滚动。"
            return
        }
        guard stitchedHeight > 0, !awaitingResumedViewport else {
            autoStartPending = true
            return
        }
        hint = nil
        stationaryStreak = 0
        isAutoScrolling = true
        wheelPixelsSinceSample = 0
        lastAutoScrollPointer = NSEvent.mouseLocation
        lastMotionAt = Date()
        let session = generation
        wheelTask?.cancel()
        wheelTask = Task { @MainActor [weak self] in
            var pulse = 0
            while !Task.isCancelled {
                guard let self, generation == session, isRunning, isAutoScrolling else { return }
                postScrollStep(Self.autoScrollStep(pulse: pulse))
                pulse = min(10, pulse + 1)
                try? await Task.sleep(for: Self.wheelInterval)
            }
        }
        onUpdate?(lastFrame, pageGrew, true)
        DebugLog.log("scroll: auto scroll engaged target=\(targetPID.map(String.init) ?? "nil")")
    }

    func stopAutoScroll() {
        autoStartPending = false
        wheelTask?.cancel()
        wheelTask = nil
        guard isAutoScrolling else { return }
        isAutoScrolling = false
        // Transparency belongs to the session, not to Auto Scroll: handing it
        // back here would eat the manual scroll the user reaches for next.
        onUpdate?(lastFrame, pageGrew, false)
        DebugLog.log("scroll: auto scroll released")
    }

    /// Stop sampling and stitch. Called by the 停止 button, Return, the bottom
    /// detector, or a second press of the global scroll hotkey.
    ///
    /// The full image is composed on the stitch queue, so a 20 000-pt page does
    /// not freeze the UI for the compose; `onFinish` still lands on the main
    /// actor.
    func finish(reason: StopReason = .user) {
        guard isRunning else { return }
        stopReason = reason
        stopSamplingTriggers()
        wheelTask?.cancel()
        wheelTask = nil
        isRunning = false
        isAutoScrolling = false
        onPassthrough?(false)
        let samplingTask = task
        samplingTask?.cancel()
        task = nil
        isComposing = true
        let session = generation
        Task { @MainActor [weak self] in
            guard let self else { return }
            await samplingTask?.value
            guard self.generation == session else { return }
            // The finger can finish its last scroll between two ticks. Include
            // that viewport before composing, including a quick one-screen capture.
            if reason == .user {
                await self.captureFrame(session: session)
            }
            guard self.generation == session else { return }
            self.readFrame = nil
            let composed = await self.worker.composedImage()
            guard self.generation == session else { return }
            self.isComposing = false
            guard let image = composed else {
                self.onCancel?("没有抓到画面，请检查屏幕录制权限后重试。")
                return
            }
            self.stitchedImage = image
            switch reason {
            case .captureInterrupted: self.hint = "采样中断，已保留捕获的内容。"
            case .heightLimit: self.hint = "已达到长图尺寸上限，可保存当前结果。"
            case .frameLimit: self.hint = "已达到拼接帧数上限，可保存当前结果。"
            case .user, .bottomReached: self.hint = nil
            }
            self.onFinish?(image, self.screen.backingScaleFactor, self.sampledFrameCount)
        }
    }

    func cancel(_ reason: String? = nil) {
        guard isRunning || isComposing else { return }
        abandon()
        onCancel?(reason)
    }

    /// Invalidate both an in-flight screen capture and a pending final compose.
    func abandon() {
        stopSamplingTriggers()
        wheelTask?.cancel()
        wheelTask = nil
        generation = UUID()
        let wasRunning = isRunning
        isRunning = false
        if wasRunning { onPassthrough?(false) }
        isAutoScrolling = false
        isComposing = false
        task?.cancel()
        task = nil
        readFrame = nil
    }

    // MARK: - Sampling

    /// Fold one stitcher result into the session's state.
    ///
    /// Split out of `captureFrame` so the stop policy can be driven with
    /// synthetic frames by the self test — the decision is about *what the
    /// stitcher saw*, and that is exactly what this function consumes.
    func record(_ step: ScrollStitchWorker.Step) {
        wheelPixelsSinceSample = 0
        sampledFrameCount = step.frameCount
        stitchedHeight = step.height
        pageGrew = step.grew
        reachedHeightLimit = step.reachedHeightLimit
        lastFrame = step.frame
        // Fed by what the stitcher actually decided, not by the clock alone: a
        // `rejected` sample (size mismatch, capture hiccup) is not evidence
        // that the page stopped, so it resets the stillness streak instead of
        // extending it.
        switch step.outcome {
        case .appended:
            rejectedFrames = 0
            hint = nil
            appendedFrameCount += 1
            frameBudget.recordGrowth(at: .now, interval: interval)
            stationaryStreak = 0
            lastMotionAt = Date()
        case .first:
            stationaryStreak = 0
            lastMotionAt = Date()
            if isRunning {
                if hint == Self.preparingHint { hint = nil }
                onPassthrough?(true)
                if autoStartPending {
                    autoStartPending = false
                    startAutoScroll()
                }
            }
        case .stationary:
            rejectedFrames = 0
            stationaryStreak += 1
        case .retraced:
            rejectedFrames = 0
            lastMotionAt = Date()
            hint = nil
            // The frame is content we already have — the page is moving back up
            // (or down through captured rows). Not growth, but not stillness
            // either: a session that counted it would end three seconds after
            // the user looked back up at something.
            stationaryStreak = 0
        case .rejected:
            stationaryStreak = 0
            lastMotionAt = Date()
            rejectedFrames += 1
            if rejectedFrames >= 2 {
                stopAutoScroll()
                hint = "请向上回滚少许，再慢慢向下滚动。"
            }
        }
        if awaitingResumedViewport, isRunning {
            awaitingResumedViewport = false
            onPassthrough?(true)
            if step.outcome == .rejected {
                autoStartPending = false
                hint = "请向上回滚少许，再慢慢向下滚动。"
            } else {
                hint = nil
                if autoStartPending {
                    autoStartPending = false
                    startAutoScroll()
                }
            }
        }
    }

    private func makeFrameReader() async throws -> FrameReader {
        let exclusions = Set(auxiliaryWindowIDs)
        if let prepareReader {
            return try await prepareReader(region, screen, includeCursor, exclusions)
        }
        let signal = frameSignal
        let request = try await ScreenCapture.prepareArea(
            region, on: screen, includeCursor: includeCursor, excludingOwnWindows: true,
            excludingWindowIDs: exclusions, includingOwnWindowNumbers: OwnWindowCapture.capturableWindowNumbers,
            includeOffscreenWindowsInFilter: true
        )
        try Task.checkCancellation()
        guard isRunning else { return { try await request.capture().image } }
        let stream = try? await ScrollFrameStream.start(request) { signal?.yield(()) }
        return { [weak self] in
            // Return/Copy can arrive between two compositor deliveries. The
            // final read takes a fresh snapshot of the same filtered crop.
            if self?.isRunning == true, let image = await stream?.image() { return image }
            return try await request.capture().image
        }
    }

    private func captureFrame(session: UUID) async {
        guard generation == session else { return }
        do {
            let captureStart = Date()
            if readFrame == nil {
                let reader = try await makeFrameReader()
                guard generation == session else { return }
                readFrame = reader
            }
            guard let readFrame else { return }
            var image = try await readFrame()
            guard generation == session else { return }
            if isRunning, sampledFrameCount == 0, ScrollStitcher.isUniformPreview(image) {
                // Let a loading window or its first post-activation paint settle
                // before that image becomes the reference for the whole capture.
                try? await Task.sleep(for: .milliseconds(60))
                if isRunning, generation == session, !Task.isCancelled,
                   let settled = try? await readFrame(), settled.width == image.width, settled.height == image.height {
                    image = settled
                }
                guard generation == session else { return }
            }
            let capturedAt = Date()
            consecutiveFailures = 0
            let step = await worker.process(image)
            guard generation == session else { return }
            let mainEnd = Date()
            ScrollPerf.log(String(
                format: "frame=%d capture=%.2f stitch=%.2f band=%.2f main=%.2f rows=%d",
                step.frameCount,
                capturedAt.timeIntervalSince(captureStart) * 1000,
                step.stitchMilliseconds,
                step.bandMilliseconds,
                mainEnd.timeIntervalSince(capturedAt) * 1000,
                step.height
            ))
            record(step)
            onFrame?(image, step.outcome, step.lastOverlap)
            if isRunning { onUpdate?(step.frame, step.grew, isAutoScrolling) }
        } catch {
            guard generation == session, isRunning, !Task.isCancelled else { return }
            readFrame = nil
            consecutiveFailures += 1
            lastMotionAt = Date()
            // A failed capture is a missing observation, not a still page.
            stationaryStreak = 0
            DebugLog.log(
                "scroll: capture failed (\(consecutiveFailures)): \(error.localizedDescription)"
            )
            if consecutiveFailures >= 3 {
                if sampledFrameCount > 0 {
                    finish(reason: .captureInterrupted)
                } else {
                    cancel("无法捕获选区：\(error.localizedDescription)")
                }
            }
        }
    }
}
