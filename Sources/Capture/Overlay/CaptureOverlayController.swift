import AppKit
import QuartzCore

/// A borderless, non-activating panel that can still become key so Escape and
/// Return reach the overlay.
final class CaptureOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func orderOut(_ sender: Any?) {
        (contentView as? CaptureOverlayView)?.relinquishTrackingCursor()
        super.orderOut(sender)
    }
}

/// Owns one overlay panel per screen and the overlay's lifecycle.
///
/// It converts the confirmed local rectangle back into global AppKit points
/// before handing it to the coordinator — the view never needs to know where
/// its screen is in the world, and the coordinator never needs to know about
/// panels.
///
/// Before the panels exist it captures one **full-screen snapshot per screen**.
/// The region editor, loupe, mosaic and export all use these same pixels.
@MainActor
final class CaptureOverlayController {
    private struct Entry {
        let panel: CaptureOverlayPanel
        let view: CaptureOverlayView
        let screen: NSScreen
    }

    private var entries: [Entry] = []
    private let mode: CaptureOverlayView.Mode
    private let prefilledSelection: CGRect?
    private let showCrosshair: Bool
    private let preferredScreen: NSScreen?
    /// Passed through to the overlay's second toolbar row (export shadow +
    /// crosshair). Optional so the offscreen harness can present panels
    /// without touching the user's preferences.
    private let settings: AppSettings?
    /// Whether the *live* fallback capture (copy-and-keep without a snapshot)
    /// should include the cursor.
    private let includeCursor: Bool
    /// OCR entry: a finished new selection confirms with `.ocr` immediately.
    private let autoConfirmOnSelectionEnd: Bool
    /// Scroll entry: the same auto-confirm, but reported through
    /// `onScrollRegionConfirmed` instead of the OCR toolbar action.
    private let autoConfirmAsScroll: Bool
    /// Recording entry: the region grammar, but the toolbar offers 开始录制
    /// and nothing starts until Return / that button is used.
    private let recordingMode: Bool
    /// 套壳 / 美化 entry: the same auto-confirm, reported through
    /// `onBeautifyRegionConfirmed`.
    private let autoConfirmAsBeautify: Bool
    /// `.window` mode: the overlay opens already hovering, and only window
    /// clicks are accepted (no rectangle dragging).
    private let startsInWindowPick: Bool
    /// Whether a plain single click may resolve to a window. Off for OCR /
    /// scroll / recording / beautify / preset entries, where a stray click must
    /// stay a no-op instead of silently switching to window capture.
    private let windowPickEnabled: Bool
    private var didFinish = false
    private var isPreparing = false
    private var initialDisplayTask: Task<Void, Never>?
    private var deliveringRegionOn: NSScreen?
    private var deliveringWindowID: CGWindowID?
    private var recoveredRegion: (rect: CGRect, shot: CapturedScreenshot)?
    /// Only the wheel switch and its hint need independent hit testing.
    private var scrollWheelPanel: ScrollWheelPanelController?
    /// Whether the session-scoped bare-Escape hot key is currently registered.
    /// It exists only while the overlay is click-through; see
    /// `installScrollEscapeHotKey`.
    private var scrollCommands = Set<HotKeyAction>()
    /// A scrolling session asked for click-through so the page keeps the wheel.
    /// The request is not applied to the whole panel (that would kill the
    /// toolbar's clicks); `applyScrollPassthroughPolicy` turns it into a
    /// per-pointer decision. See `setScrollPassthrough`.
    private var scrollPassthroughRequested = false
    private var scrollAutoDriving = false
    /// Polls `NSEvent.mouseLocation` while the session runs click-through. The
    /// panel cannot receive pointer events in that state, so a timer is the only
    /// way to know the pointer reached the toolbar.
    private var scrollPointerTimer: Timer?
    /// Pointer source for the hot-zone policy. Production reads the real
    /// pointer; the self test injects a point so the verdict does not depend on
    /// where the mouse happens to be during the run.
    var scrollPointerLocationOverride: CGPoint?
    /// Multi-window selection accumulated across panels, in global AppKit
    /// points and in click order (later clicks are drawn on top). The view owns
    /// its own per-screen highlight; this list is what makes a cross-screen
    /// selection possible.
    private let windowSelection = MultiWindowSelection()
    /// 录制中: the recording HUD that replaces the capture toolbar. It is a
    /// separate panel because the overlay is click-through for the session (the
    /// recorded app has to stay usable) but the controls must take clicks.
    private var recordingIndicator: RecordingIndicatorController?
    /// The panel that owns the selection being recorded.
    private var recordingEntry: Entry?
    /// True from the moment 开始录制 is confirmed until the session is torn
    /// down. Guards a second confirm and makes the teardown idempotent.
    private var recordingIsLive = false

    /// Global rectangle in bottom-left AppKit points, plus the annotations
    /// normalised to that rectangle.
    var onRegionConfirmed: ((CGRect, [Annotation], CaptureToolbarAction, CapturedScreenshot?) -> Void)?
    /// 录制中: the user confirmed 开始录制. The overlay deliberately stays open
    /// and becomes the recording UI; the coordinator starts the stream and
    /// reports the clock back through `updateRecordingHUD`.
    var onRecordingStarted: ((CGRect, NSScreen) -> Void)?
    /// The HUD's pause/resume button. The coordinator owns the recorder.
    var onRecordingPauseToggle: (() -> Void)?
    /// The HUD's stop button.
    var onRecordingStop: (() -> Void)?
    /// "Copy and keep". `CapturedScreenshot?` is `nil` only when neither the
    /// startup snapshot nor a temporary live capture produced pixels.
    var onCopyKeeping: ((CGRect, [Annotation], CapturedScreenshot?) -> Void)?
    /// Multi-window mode: the full selection, with global frames.
    var onWindowsConfirmed: (([(CGWindowID, CGRect)]) -> Void)?
    /// Window pick confirmed: the window id and its global frame.
    var onWindowPicked: ((CGWindowID, CGRect) -> Void)?
    /// Scroll entry: a new box is ready, in global points. The overlay stays
    /// open — the coordinator starts the session and drives the viewfinder.
    var onScrollSessionStarted: ((CGRect, NSScreen, CaptureOverlayView) -> Void)?
    /// The central automatic wheel switch.
    var onScrollToggleAuto: (() -> Void)?
    var onScrollStop: (() -> Void)?
    /// Confirm the long image with Return or the toolbar's checkmark.
    var onScrollConfirm: (() -> Void)?
    /// The finished long image was discarded (Esc or the shortcut).
    var onScrollClose: (() -> Void)?
    var onScrollResume: (() -> Void)?
    var onScrollAction: ((CaptureToolbarAction) -> Void)?
    var onScrollCopyCurrent: (([Annotation]) -> Void)?
    /// The box moved/resized; the session must sample the new global rectangle.
    var onScrollRegionCommitted: ((CGRect, NSScreen) -> Void)?
    /// The user's own wheel, forwarded to the page under the overlay.
    var onScrollWheel: ((NSEvent) -> Void)?
    var onScrollControlWheel: ((NSEvent) -> Void)?
    /// 套壳 / 美化 entry: a finished new box, in global points.
    var onBeautifyRegionConfirmed: ((CGRect, CapturedScreenshot?) -> Void)?
    var onCancelled: (() -> Void)?

    init(
        mode: CaptureOverlayView.Mode,
        prefilledSelection: CGRect?,
        showCrosshair: Bool,
        preferredScreen: NSScreen? = nil,
        includeCursor: Bool = false,
        settings: AppSettings? = nil,
        autoConfirmOnSelectionEnd: Bool = false,
        autoConfirmAsScroll: Bool = false,
        recordingMode: Bool = false,
        autoConfirmAsBeautify: Bool = false,
        startsInWindowPick: Bool = false,
        windowPickEnabled: Bool = true
    ) {
        self.mode = mode
        self.prefilledSelection = prefilledSelection
        self.showCrosshair = showCrosshair
        self.preferredScreen = preferredScreen
        self.settings = settings
        self.includeCursor = includeCursor
        self.autoConfirmOnSelectionEnd = autoConfirmOnSelectionEnd
        self.autoConfirmAsScroll = autoConfirmAsScroll
        self.recordingMode = recordingMode
        self.autoConfirmAsBeautify = autoConfirmAsBeautify
        self.startsInWindowPick = startsInWindowPick
        self.windowPickEnabled = windowPickEnabled
    }

    var isPresenting: Bool { !entries.isEmpty || isPreparing }

    /// Test seams: the self test drives the real panels and asserts that a
    /// picked/empty single click leaves them in the expected state.
    var overlayViewsForTesting: [CaptureOverlayView] { entries.map(\.view) }
    var panelsForTesting: [CaptureOverlayPanel] { entries.map(\.panel) }
    var hasPanelsForTesting: Bool { !entries.isEmpty }
    /// The click-through flag of every live panel, in screen order. The scroll
    /// session must put it back to `false` when it ends.
    var panelPassthroughForTesting: [Bool] { entries.map(\.panel.ignoresMouseEvents) }

    /// Build the real panels synchronously, skipping the ScreenCaptureKit
    /// snapshot. The lifecycle under test (a pick closes every panel) does not
    /// depend on the backdrop, and the async snapshot can take seconds or wedge
    /// under a busy window server.
    func presentPanelsForTesting(on screen: NSScreen, snapshot: CapturedScreenshot? = nil) {
        guard entries.isEmpty, !isPreparing, !didFinish else { return }
        buildPanels(screens: [screen], snapshots: snapshot.map { [screen.displayID: $0] } ?? [:])
    }

    // MARK: - Presentation

    /// Capture the snapshots **before** any panel exists, then build the
    /// panels. Failure is not fatal: the overlay opens without a base image and
    /// mosaic previews degrade to a placeholder.
    func present() {
        guard entries.isEmpty, !isPreparing, !didFinish else { return }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        isPreparing = true
        // Freeze the desktop before activation can raise Unseen's other windows.
        OverlayActivation.begin()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshots = await ScreenCapture.captureDisplays(screens, includeCursor: self.includeCursor)
            self.isPreparing = false
            guard !self.didFinish, self.entries.isEmpty else { return }
            self.buildPanels(screens: screens, snapshots: snapshots)
        }
    }

    private func buildPanels(
        screens: [NSScreen],
        snapshots: [CGDirectDisplayID: CapturedScreenshot]
    ) {
        let mouseLocation = NSEvent.mouseLocation
        DebugLog.log(
            "overlay: buildPanels screens=\(screens.count) snapshots=\(snapshots.count) "
            + "isActive=\(NSApp.isActive) policy=\(NSApp.activationPolicy().rawValue)"
        )

        // Activate *before* ordering the panels. Presentation now happens
        // after an async snapshot, and an inactive app's fresh non-activating
        // panel can be ordered on screen without ever getting a display pass —
        // the overlay then looks blank until the first pointer event.
        // Activating first and forcing a display after ordering narrows that
        // gap; the first pointer-down is also what makes the window server
        // composite the fresh surface in the environment we tested.
        OverlayActivation.activate()
        DebugLog.log("overlay: activate requested, isActive=\(NSApp.isActive)")

        windowSelection.onChange = { [weak self] in
            for entry in self?.entries ?? [] { entry.view.windowSelectionDidChange() }
        }
        for screen in screens {
            let panel = CaptureOverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none
            panel.isMovableByWindowBackground = false
            panel.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
                .stationary,
                .ignoresCycle
            ]
            panel.ignoresMouseEvents = false
            // Without this AppKit does not deliver mouseMoved, so the
            // multi-window hover highlight and the crosshair would never update.
            panel.acceptsMouseMovedEvents = true

            let localPrefill = Self.localRect(
                for: prefilledSelection,
                on: screen
            )

            let snapshot = snapshots[screen.displayID]
            // Derive pixels-per-point from the actual image, so a scaled
            // display's snapshot maps correctly even if it is not exactly 2×.
            let imageScale: CGSize = {
                guard let snapshot else { return .zero }
                let width = max(1, screen.frame.width)
                let height = max(1, screen.frame.height)
                return CGSize(
                    width: CGFloat(snapshot.image.width) / width,
                    height: CGFloat(snapshot.image.height) / height
                )
            }()

            let view = CaptureOverlayView(
                frame: CGRect(origin: .zero, size: screen.frame.size),
                mode: mode,
                prefilledSelection: localPrefill,
                showCrosshair: showCrosshair,
                rendersOffscreen: false,
                baseImage: snapshot?.image,
                baseImageScale: imageScale,
                autoConfirmOnSelectionEnd: autoConfirmOnSelectionEnd,
                startsInWindowPick: startsInWindowPick,
                windowPickEnabled: windowPickEnabled,
                showLoupe: settings?.showLoupe ?? true,
                scrollMode: autoConfirmAsScroll,
                scrollPreviewEnabled: settings?.scrollCaptureShowsHUD ?? true,
                externalScrollControls: true,
                recordingMode: recordingMode,
                settings: settings
            )
            view.windowSelection = windowSelection
            view.screenFrame = screen.frame
            view.onConfirm = { [weak self, weak view] localRect, annotations, action in
                self?.finishRegion(localRect, annotations: annotations, action: action, on: screen, snapshot: snapshot,
                                   windowID: view?.wholeWindowID(for: localRect))
            }
            view.onCopyKeeping = { [weak self, weak view] localRect, annotations in
                self?.copyKeeping(
                    localRect,
                    annotations: annotations,
                    on: screen,
                    snapshot: snapshot,
                    windowID: view?.wholeWindowID(for: localRect)
                )
            }
            let canSwitchToScroll = mode == .region && !autoConfirmOnSelectionEnd && !recordingMode && !startsInWindowPick
            if autoConfirmAsScroll || canSwitchToScroll {
                // The overlay is *not* closed here: that is the whole change.
                // The pod and the controls live in this same panel, and the
                // selection stays visible and grabbable for the entire session.
                let startScroll: (CGRect) -> Void = { [weak self, weak view] localRect in
                    guard let self, let view else { return }
                    let global = Self.globalRect(localRect, on: screen)
                    for entry in self.entries where entry.view !== view { entry.panel.orderOut(nil) }
                    self.presentScrollPreview(for: global, on: screen)
                    self.onScrollSessionStarted?(global, screen, view)
                }
                if autoConfirmAsScroll {
                    view.onSelectionDrawn = { rect, _ in startScroll(rect) }
                } else if onScrollSessionStarted != nil {
                    view.onStartScroll = startScroll
                }
                view.onScrollToggleAuto = { [weak self] in self?.onScrollToggleAuto?() }
                view.onScrollStop = { [weak self] in self?.onScrollStop?() }
                view.onScrollConfirm = { [weak self] in self?.onScrollConfirm?() }
                view.onScrollClose = { [weak self] in self?.onScrollClose?() }
                view.onScrollResume = { [weak self] in self?.onScrollResume?() }
                view.onScrollAction = { [weak self] action in self?.onScrollAction?(action) }
                view.onScrollCopyCurrent = { [weak self] annotations in
                    self?.onScrollCopyCurrent?(annotations)
                }
                view.onScrollRegionCommitted = { [weak self] localRect in
                    guard let self else { return }
                    let global = Self.globalRect(localRect, on: screen)
                    self.presentScrollPreview(for: global, on: screen)
                    self.onScrollRegionCommitted?(global, screen)
                }
                view.onScrollWheel = { [weak self] event in self?.onScrollWheel?(event) }
            } else if autoConfirmAsBeautify {
                view.onSelectionDrawn = { [weak self] localRect, _ in
                    self?.finishBeautifyRegion(localRect, on: screen, snapshot: snapshot)
                }
            }
            view.onWindowsConfirmed = { [weak self] selection in
                self?.finishWindows(selection)
            }
            view.onWindowPicked = { [weak self] windowID, localRect in
                self?.finishPickedWindow(windowID, localRect: localRect, on: screen)
            }
            view.onCancel = { [weak self] in
                self?.cancel()
            }

            panel.contentView = view
            panel.makeFirstResponder(view)
            panel.orderFrontRegardless()
            // Explicitly place the panel above every other window in its level;
            // orderFrontRegardless alone can leave the surface ordered but not
            // composited until the next mouse-down in some display states.
            panel.order(.above, relativeTo: 0)
            DebugLog.log(
                "overlay: ordered \(screen.localizedName) visible=\(panel.isVisible) "
                + "alpha=\(panel.alphaValue) frame=\(NSStringFromRect(panel.frame))"
            )
            entries.append(Entry(panel: panel, view: view, screen: screen))
        }

        // The panel under the pointer becomes key; other screens are still
        // dimmed and clickable.
        let keyEntry = entries.first { entry in
            if let preferredScreen {
                return entry.screen === preferredScreen
            }
            return entry.screen.frame.contains(mouseLocation)
        } ?? entries[0]
        keyEntry.panel.makeKeyAndOrderFront(nil)
        keyEntry.panel.makeFirstResponder(keyEntry.view)
        DebugLog.log(
            "overlay: keyed isKey=\(keyEntry.panel.isKeyWindow) "
            + "appKey=\(NSApp.keyWindow === keyEntry.panel)"
        )

        // Force the first frame now; see the activation note above.
        for entry in entries {
            entry.view.needsDisplay = true
            entry.view.displayIfNeeded()
        }
        CATransaction.flush()

        // A newly ordered panel occasionally misses its first display pass
        // when presentation follows an async snapshot: the window server has
        // the surface, but the content is only committed after the next user
        // event (which made the first hotkey look blank until the user
        // dragged). Re-assert the display on the next run-loop turns.
        initialDisplayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self, !self.didFinish, self.deliveringRegionOn == nil,
                  !self.scrollPassthroughRequested, !self.recordingIsLive else { return }
            DebugLog.log(
                "overlay: reassert display isActive=\(NSApp.isActive) "
                + "keyWindow=\(String(describing: NSApp.keyWindow))"
            )
            OverlayActivation.activate()
            for entry in self.entries {
                entry.panel.orderFrontRegardless()
                if entry.screen.frame.contains(NSEvent.mouseLocation) {
                    entry.panel.makeKeyAndOrderFront(nil)
                }
                entry.panel.viewsNeedDisplay = true
                entry.view.needsDisplay = true
                entry.view.displayIfNeeded()
            }
            CATransaction.flush()
            // This second activation can raise the app's other windows again;
            // put them back behind the front app.
            OverlayActivation.sinkIfNeeded()
        }
    }

    // MARK: - Scrolling viewfinder

    /// Position the central switch over the selected region.
    func presentScrollPreview(for globalRect: CGRect, on screen: NSScreen) {
        let placement = ScrollPreviewPlacement.make(
            region: globalRect,
            screen: screen.frame
        )
        if scrollWheelPanel == nil {
            let panel = ScrollWheelPanelController()
            panel.onToggleAutoScroll = { [weak self] in self?.onScrollToggleAuto?() }
            panel.onResume = { [weak self] in self?.onScrollResume?() }
            panel.onWheel = { [weak self] event in self?.onScrollControlWheel?(event) }
            scrollWheelPanel = panel
            DebugLog.log("scroll: wheel control at \(NSStringFromRect(placement.control))")
        }
        scrollWheelPanel?.present(placement: placement)
    }

    /// Feed the live viewfinder. Called by the coordinator after every sample.
    func updateScrollPreview(
        preview: ScrollPreviewFrame?,
        phase: ScrollPreviewPod.Phase,
        autoScrolling: Bool
    ) {
        if scrollAutoDriving != autoScrolling {
            scrollAutoDriving = autoScrolling
            applyScrollPassthroughPolicy()
        }
        scrollWheelPanel?.update(phase: phase, autoScrolling: autoScrolling)
        for entry in entries {
            entry.view.updateScrollPreview(preview: preview, phase: phase, autoScrolling: autoScrolling)
        }
    }

    /// Report temporary preparation, permission or matching status.
    func setScrollHint(_ hint: String?) {
        scrollWheelPanel?.setHint(hint)
    }

    func presentScrollResult(_ image: CGImage?, resumable: Bool = false) {
        scrollAutoDriving = false
        scrollWheelPanel?.update(phase: .finished, autoScrolling: false, resumable: resumable)
        for entry in entries {
            entry.view.presentScrollResult(image, resumable: resumable)
        }
    }

    // Modal save panels need Return and Escape for themselves. Keep the
    // editor and captured pixels alive until the destination accepts them.
    func suspendScrollControls() {
        releaseScrollCommands()
        scrollWheelPanel?.suspend()
        for entry in entries { entry.panel.orderOut(nil) }
    }

    func restoreScrollControls() {
        guard !didFinish, let selected = entries.first(where: { $0.view.isScrollActive }) else { return }
        OverlayActivation.activate()
        selected.panel.makeKeyAndOrderFront(nil)
        selected.panel.makeFirstResponder(selected.view)
        scrollWheelPanel?.restore()
    }

    /// Mouse-transparency for the capture panels. While it is on, the wheel
    /// reaches the page underneath; the viewfinder keeps its own window and
    /// stays clickable.
    ///
    /// Transparency alone is not enough. macOS delivers a scroll wheel to the
    /// window under the pointer *of the active application*; when this app is
    /// the active one and its full-screen panel has just been made
    /// click-through, the wheel is addressed to that panel and then discarded —
    /// it reaches neither the view's `scrollWheel` nor the page. Measured on
    /// the shipping build: 8 of 8 physical wheels disappeared this way.
    ///
    /// So the session also hands activation to the application that owns the
    /// page, exactly as if the user had clicked it. The overlay keeps drawing
    /// (its level is `.screenSaver`, far above the page) and the viewfinder is
    /// a separate window, so both stay visible and clickable.
    ///
    /// "Click-through" is not a property of the whole panel any more, because
    /// the capture toolbar — ✕, 拷贝, 保存, OCR — is a subview of that same
    /// panel: with the panel click-through its clicks fell on the page and the
    /// ✕ looked broken. The request is applied per pointer position instead:
    /// click-through everywhere, so the page keeps the wheel, and an interactive
    /// window exactly while the pointer is on the toolbar
    /// (`applyScrollPassthroughPolicy`). The toolbar stays reachable, the page
    /// keeps scrolling natively, and no wheel is ever re-posted.
    func setScrollPassthrough(_ enabled: Bool, targetPID: pid_t? = nil) {
        guard !didFinish else { return }
        if enabled {
            let alreadyRequested = scrollPassthroughRequested
            scrollPassthroughRequested = true
            // The page now owns the keyboard, so there is no `keyDown` left
            // for Esc. Own it for as long as the passthrough lasts.
            installScrollCommands()
            if !alreadyRequested { startScrollPointerTracking() }
            // Give the page's own application the wheel. `activate` is what
            // makes the difference between "transparent and scrolling" and
            // "transparent and swallowing".
            if targetPID == ProcessInfo.processInfo.processIdentifier {
                // The overlay and the scrolling document belong to this process.
                // Keep the overlay in front while giving the document keyboard focus.
                NSApp.windows.first(where: { $0 is MainWindow && $0.isVisible })?.makeKey()
            } else if let targetPID,
                      let pageApp = NSRunningApplication(processIdentifier: targetPID) {
                DebugLog.log(
                    "scroll: handing activation to \(pageApp.localizedName ?? "?") "
                        + "(pid \(targetPID))"
                )
                pageApp.activate(options: [])
                DebugLog.log(
                    "scroll: page activation requested, ours=\(NSApp.isActive) "
                        + "front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")"
                )
            }
            applyScrollPassthroughPolicy()
        } else {
            scrollPassthroughRequested = false
            stopScrollPointerTracking()
            for entry in entries {
                entry.view.setScrollPointerOverToolbar(false)
                if entry.panel.ignoresMouseEvents {
                    entry.panel.ignoresMouseEvents = false
                }
            }
            // Inline text and the input method own Return and Escape again.
            releaseScrollCommands()
            // The overlay is the interaction surface again: after a scroll run
            // that was click-through, the wheel, Return and Esc must come back
            // to it. Asked for unconditionally because `NSApp.isActive` reports
            // true while another app is frontmost in this state (measured on
            // the shipping build), so gating on it skipped the request.
            OverlayActivation.activate()
            entries.first(where: { $0.view.isScrollActive })?.panel.makeKey()
            DebugLog.log(
                "scroll: activation back to us requested "
                    + "ours=\(NSApp.isActive) "
                    + "front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")"
            )
        }
        DebugLog.log(
            "scroll: panel passthrough=\(enabled) appActive=\(NSApp.isActive)"
        )
    }

    /// Turn the session's click-through request into a per-pointer decision.
    ///
    /// * pointer away from the toolbar → the panel ignores mouse events, so the
    ///   page under it gets the wheel natively;
    /// * pointer on the toolbar → the panel is an ordinary (but non-activating)
    ///   window again, so the plate's controls take the click even though the
    ///   page is still the active application.
    ///
    /// Only the difference is written, so a 60 Hz tick does not churn the
    /// window server. The interactive ring is the toolbar plus a few points
    /// (`CaptureOverlayView.scrollToolbarHotMargin`); everything else stays
    /// click-through, including the rest of the selection.
    private func applyScrollPassthroughPolicy() {
        guard scrollPassthroughRequested, !didFinish else { return }
        let pointer = scrollPointerLocationOverride ?? NSEvent.mouseLocation
        for entry in entries {
            // A wheel posted at the selection must reach the document even when
            // the hardware pointer is parked over the toolbar. The separate
            // preview window keeps its pause/stop controls during auto scroll.
            let hot = !scrollAutoDriving && (entry.view.scrollToolbarScreenFrame.map { frame in
                frame.insetBy(
                    dx: -CaptureOverlayView.scrollToolbarHotMargin,
                    dy: -CaptureOverlayView.scrollToolbarHotMargin
                ).contains(pointer)
            } ?? false)
            entry.view.setScrollPointerOverToolbar(hot)
            let ignoresMouseEvents = !hot
            guard entry.panel.ignoresMouseEvents != ignoresMouseEvents else { continue }
            if ignoresMouseEvents { entry.view.relinquishTrackingCursor() }
            entry.panel.ignoresMouseEvents = ignoresMouseEvents
            DebugLog.log(
                "scroll: pointer \(hot ? "on" : "off") the toolbar → panel "
                    + (ignoresMouseEvents ? "click-through" : "interactive")
                    + " pointer=\(NSStringFromPoint(pointer))"
            )
        }
    }

    /// Track the pointer for as long as the session is click-through. A timer is
    /// the only transport available: the click-through panel deliberately
    /// receives no mouse events, and a global event monitor would need
    /// Accessibility / Input Monitoring access this app does not ask for (see
    /// `GlobalHotKeyCenter`). The poll is main-thread, allocation-free and only
    /// alive for a scrolling session.
    private func startScrollPointerTracking() {
        guard scrollPointerTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { self.applyScrollPassthroughPolicy() }
        }
        RunLoop.main.add(timer, forMode: .common)
        scrollPointerTimer = timer
    }

    private func stopScrollPointerTracking() {
        scrollPointerTimer?.invalidate()
        scrollPointerTimer = nil
    }

    /// Register bare Esc for the click-through window of a scroll session.
    ///
    /// The handler funnels into `CaptureOverlayView.handleScrollEscape()`, so
    /// Esc ends exactly like it does in region / window / full-screen mode:
    /// cancel the sampling (or discard the pending long image), close the
    /// overlay and viewfinder, restore the mouse-transparency flag and hand
    /// activation back. Carbon hot keys are the app's existing transport and
    /// need no Accessibility grant.
    private func installScrollCommands() {
        guard scrollCommands.isEmpty else { return }
        scrollCommands = GlobalHotKeyCenter.shared.registerScrollCommands { [weak self] key in
            guard let self, !self.didFinish else { return }
            _ = self.entries.first(where: { $0.view.isScrollActive })?.view.handleScrollKey(key)
        }
    }

    private func releaseScrollCommands() {
        for command in scrollCommands { GlobalHotKeyCenter.shared.unregister(command) }
        scrollCommands.removeAll()
    }

    var isScrollEscapeHotKeyInstalledForTesting: Bool { scrollCommands.contains(.scrollEscape) }

    /// Test seam: whether the session still wants the panels click-through.
    var scrollPassthroughRequestedForTesting: Bool { scrollPassthroughRequested }
    /// Test seam: whether the pointer poller is alive.
    var isScrollPointerTrackingForTesting: Bool { scrollPointerTimer != nil }
    /// Test seam: re-evaluate the hot-zone policy without waiting for a tick.
    func applyScrollPassthroughPolicyForTesting() { applyScrollPassthroughPolicy() }


    func close() {
        // Also marks the controller finished so a snapshot task that is still
        // in flight cannot build panels after an early cancel.
        didFinish = true
        isPreparing = false
        initialDisplayTask?.cancel()
        deliveringRegionOn = nil
        deliveringWindowID = nil
        recoveredRegion = nil
        // A direct close (cancel, a failed start) must never leave the
        // recording HUD or the pointer poller behind.
        recordingIndicator?.hide()
        recordingIndicator = nil
        recordingEntry?.view.endRecordingUI()
        recordingEntry = nil
        recordingIsLive = false
        // A cancel can arrive while the session is still click-through (Esc,
        // the scroll hotkey, a failed sample); never leave bare Esc owned by us or
        // a transparent panel behind. The pointer poller that keeps the toolbar
        // clickable goes with it, or it would tick forever on a dead session.
        scrollPassthroughRequested = false
        stopScrollPointerTracking()
        releaseScrollCommands()
        scrollWheelPanel?.close()
        scrollWheelPanel = nil
        OverlayActivation.logWindowOrder("close-before")
        for entry in entries {
            let number = entry.panel.windowNumber
            let wasKey = entry.panel.isKeyWindow
            entry.panel.ignoresMouseEvents = false
            entry.panel.orderOut(nil)
            DebugLog.log(
                "overlay: ordered out panel #\(number) wasKey=\(wasKey) "
                + "keyNow=\(NSApp.keyWindow?.windowNumber ?? -1)"
            )
            OverlayActivation.logWindowOrder("close-after-out")
            entry.panel.contentView = nil
        }
        entries.removeAll()
        windowSelection.clear()
        // Ordering out the key panel hands key status to the next window this
        // app owns (the settings page) and AppKit orders it in, which lifts it
        // above the application the user came from — the flash the finish path
        // must not show. Put the recorded windows straight back; this runs in
        // the same run-loop turn as the order-out, so the window server only
        // ever commits the restored order.
        OverlayActivation.sinkIfNeeded()
        OverlayActivation.logWindowOrder("close-after-sink")
    }

    // MARK: - Copy and keep

    /// The overlay must stay open, so it cannot be closed for a live shot. The
    /// startup snapshot is the normal source; when it is unavailable (screen
    /// recording denied or a transient failure) the panels are hidden just long
    /// enough to sample the live desktop and then restored with their state.
    private func copyKeeping(
        _ localRect: CGRect,
        annotations: [Annotation],
        on screen: NSScreen,
        snapshot: CapturedScreenshot?,
        windowID: CGWindowID?
    ) {
        guard !didFinish, deliveringRegionOn == nil else { return }
        let global = Self.globalRect(localRect, on: screen)

        let cached = Self.selectedShot(snapshot, localRect, screen)
            ?? (recoveredRegion?.rect == global ? recoveredRegion?.shot : nil)
        if windowID == nil, let cached {
            onCopyKeeping?(global, annotations, cached)
            return
        }

        // The snapshot may be missing after a display change. Exclude the
        // selection panels so a fallback can sample without hiding the UI.
        let panelIDs = Set(entries.map { CGWindowID($0.panel.windowNumber) })
        Task { @MainActor [weak self] in
            guard let self else { return }
            var shot = await Self.regionWindowShot(windowID, matching: global.size, capture: captureRegionWindow) ?? cached
            if shot == nil {
                shot = try? await ScreenCapture.captureArea(
                    global, on: screen, includeCursor: includeCursor, excludingWindowIDs: panelIDs
                )
            }
            guard !didFinish, deliveringRegionOn == nil else { return }
            let export = shot.map { Self.displayCrop($0, windowID: windowID) }
            onCopyKeeping?(global, annotations, export)
        }
    }

    /// Crop the selection out of a full-screen snapshot. The snapshot is
    /// screen-sized in pixels; the selection is bottom-left points local to
    /// that screen.
    static func crop(_ snapshot: CapturedScreenshot, localRect: CGRect, screenSize: CGSize) -> CGImage? {
        let frame = CGRect(origin: .zero, size: screenSize)
        let pixels = CGSize(width: snapshot.image.width, height: snapshot.image.height)
        guard let region = ScreenCapture.pixelRect(for: localRect, in: frame, pixelSize: pixels) else { return nil }
        return snapshot.image.cropping(to: region)
    }

    // MARK: - Finish

    private func finishRegion(
        _ localRect: CGRect,
        annotations: [Annotation],
        action: CaptureToolbarAction,
        on screen: NSScreen,
        snapshot: CapturedScreenshot?,
        windowID: CGWindowID?
    ) {
        guard !didFinish, deliveringRegionOn == nil else { return }
        let global = Self.globalRect(localRect, on: screen)

        // 录制 is the one delivery action that does *not* close the overlay:
        // the selector becomes the recording UI. The mask, the border, its
        // handles, the size chip and the crosshair stay exactly where the
        // screenshot overlay put them; only the toolbar is swapped for the
        // recording HUD, in the same place.
        if action == .record, recordingMode {
            beginRecordingSession(on: screen)
            onRecordingStarted?(global, screen)
            return
        }

        guard let onRegionConfirmed else { cancel(); return }
        initialDisplayTask?.cancel()
        deliveringRegionOn = screen
        deliveringWindowID = windowID
        for entry in entries { entry.panel.orderOut(nil) }
        OverlayActivation.sinkIfNeeded()
        onRegionConfirmed(global, annotations, action, Self.selectedShot(snapshot, localRect, screen))
    }

    /// Keep a fallback frame if the initial display snapshot was unavailable and
    /// the user retries the same selection after dismissing the save panel.
    func pixelsForRegionDelivery(_ rect: CGRect, snapshot: CapturedScreenshot?) async throws -> CapturedScreenshot {
        guard let screen = deliveringRegionOn else { throw CaptureError.noDisplay }
        let windowShot = await Self.regionWindowShot(deliveringWindowID, matching: rect.size, capture: captureRegionWindow)
        guard !didFinish else { throw CancellationError() }
        if let windowShot { return windowShot }
        if let snapshot { return Self.displayCrop(snapshot, windowID: deliveringWindowID) }
        if let recoveredRegion, recoveredRegion.rect == rect {
            return Self.displayCrop(recoveredRegion.shot, windowID: deliveringWindowID)
        }
        let panelIDs = Set(entries.map { CGWindowID($0.panel.windowNumber) })
        let shot = try await ScreenCapture.captureArea(
            rect, on: screen, includeCursor: includeCursor, excludingWindowIDs: panelIDs
        )
        guard !didFinish else { throw CancellationError() }
        recoveredRegion = (rect, shot)
        if let view = entries.first(where: { $0.screen === screen })?.view,
           let localRect = Self.localRect(for: rect, on: screen) {
            view.retainRegionPixels(shot.image, in: localRect)
        }
        return Self.displayCrop(shot, windowID: deliveringWindowID)
    }

    func restoreRegionEditing() {
        guard !didFinish, let screen = deliveringRegionOn else { return }
        deliveringRegionOn = nil
        deliveringWindowID = nil
        OverlayActivation.activate()
        for entry in entries { entry.panel.orderFrontRegardless() }
        if let selected = entries.first(where: { $0.screen === screen }) {
            selected.panel.makeKeyAndOrderFront(nil)
            selected.panel.makeFirstResponder(selected.view)
        }
    }

    private func captureRegionWindow(_ id: CGWindowID) async throws -> CapturedScreenshot {
        try await ScreenCapture.captureWindow(id, includeCursor: includeCursor)
    }

    static func displayCrop(_ shot: CapturedScreenshot, windowID: CGWindowID?) -> CapturedScreenshot {
        guard windowID != nil, shot.contour == .region else { return shot }
        return CapturedScreenshot(image: shot.image, scale: shot.scale, contour: .windowFromDisplay)
    }

    static func regionWindowShot(
        _ id: CGWindowID?, matching size: CGSize,
        capture: (CGWindowID) async throws -> CapturedScreenshot
    ) async -> CapturedScreenshot? {
        guard let id, let shot = try? await capture(id) else { return nil }
        let pixel = 1 / shot.scale
        // The window may have resized since the selection was made.
        guard abs(shot.pointSize.width - size.width) <= pixel,
              abs(shot.pointSize.height - size.height) <= pixel
        else { return nil }
        return shot
    }

    // MARK: - Live recording

    /// Switch the overlay into its recording state: freeze the selection, make
    /// every panel click-through (the user keeps working inside the recorded
    /// area) and put the HUD exactly where the capture toolbar was.
    private func beginRecordingSession(on screen: NSScreen) {
        guard !recordingIsLive,
              let entry = entries.first(where: { $0.screen === screen }) ?? entries.first
        else { return }
        recordingIsLive = true
        recordingEntry = entry

        entry.view.beginRecordingUI()
        for panelEntry in entries {
            panelEntry.view.relinquishTrackingCursor()
            panelEntry.panel.ignoresMouseEvents = true
        }

        let hudOrigin = Self.recordingHUDOrigin(
            controlFrame: entry.view.recordingControlFrame,
            screenFrame: screen.frame
        )
        let indicator = RecordingIndicatorController()
        indicator.onPauseToggle = { [weak self] in self?.onRecordingPauseToggle?() }
        indicator.onStop = { [weak self] in self?.onRecordingStop?() }
        indicator.show(state: .recording, elapsedText: "00:00", origin: hudOrigin)
        recordingIndicator = indicator
        // The stream's own-window exclusion is a snapshot taken a moment from
        // now; make sure this panel has actually reached the window server by
        // then (a fresh borderless panel is otherwise only queued locally).
        indicator.panel?.displayIfNeeded()
        CATransaction.flush()

        DebugLog.log(
            "overlay: recording started region="
            + "\(NSStringFromRect(entry.view.committedRect ?? .zero)) "
            + "hud=\(NSStringFromPoint(hudOrigin))"
        )
    }

    /// Centre the HUD (208 × 40) on the toolbar frame it replaces, clamped to
    /// the display. Pure, so the self test can prove the placement.
    static func recordingHUDOrigin(
        controlFrame: CGRect,
        screenFrame: CGRect,
        panelSize: CGSize = RecordingIndicatorPlacement.panelSize,
        margin: CGFloat = 6
    ) -> CGPoint {
        let size = panelSize
        let x = controlFrame.midX - size.width / 2
        let y = controlFrame.midY - size.height / 2
        let maxX = max(screenFrame.minX + margin, screenFrame.maxX - size.width - margin)
        let maxY = max(screenFrame.minY + margin, screenFrame.maxY - size.height - margin)
        return CGPoint(
            x: min(max(x, screenFrame.minX + margin), maxX).rounded(),
            y: min(max(y, screenFrame.minY + margin), maxY).rounded()
        )
    }

    /// The coordinator's clock / pause state, mirrored into the HUD.
    func updateRecordingHUD(state: RecordingState, elapsedText: String) {
        recordingIndicator?.update(state: state, elapsedText: elapsedText)
    }

    /// Tear the recording UI down: hide the HUD, return the panels to their
    /// normal click-through/visible state and close the overlay. Idempotent —
    /// stop, failure and cancel all funnel here.
    func finishRecordingSession() {
        guard recordingIsLive || recordingIndicator != nil else {
            close()
            return
        }
        recordingIndicator?.hide()
        recordingIndicator = nil
        recordingEntry?.view.endRecordingUI()
        recordingEntry = nil
        recordingIsLive = false
        close()
    }

    var isRecordingSessionForTesting: Bool { recordingIsLive }
    var recordingIndicatorForTesting: RecordingIndicatorController? { recordingIndicator }
    /// Every live overlay panel's window number, for the own-window exclusion
    /// proof (the screen panels are the ones that draw the mask and border).
    var panelWindowNumbersForTesting: [Int] { entries.map(\.panel.windowNumber) }

    private static func selectedShot(_ snapshot: CapturedScreenshot?, _ rect: CGRect, _ screen: NSScreen) -> CapturedScreenshot? {
        guard let snapshot, let image = crop(snapshot, localRect: rect, screenSize: screen.frame.size) else { return nil }
        return CapturedScreenshot(image: image, scale: snapshot.scale)
    }

    private func finishBeautifyRegion(_ localRect: CGRect, on screen: NSScreen, snapshot: CapturedScreenshot?) {
        guard !didFinish else { return }
        didFinish = true
        let global = Self.globalRect(localRect, on: screen)
        close()
        if let onBeautifyRegionConfirmed {
            onBeautifyRegionConfirmed(global, Self.selectedShot(snapshot, localRect, screen))
        } else {
            onCancelled?()
        }
    }

    // MARK: - Window pick

    private func finishPickedWindow(
        _ windowID: CGWindowID,
        localRect: CGRect,
        on screen: NSScreen
    ) {
        guard !didFinish else { return }
        didFinish = true
        let global = Self.globalRect(localRect, on: screen)
        close()
        if let onWindowPicked {
            onWindowPicked(windowID, global)
        } else {
            onCancelled?()
        }
    }

    private func finishWindows(_ selection: [(CGWindowID, CGRect)]) {
        guard !didFinish, !selection.isEmpty else {
            NSSound.beep()
            return
        }
        didFinish = true
        // Click order is the z-order: the last window the user added is drawn
        // last, so it wins where two windows overlap.
        close()
        if let onWindowsConfirmed {
            onWindowsConfirmed(selection)
        } else {
            onCancelled?()
        }
    }

    private func cancel() {
        guard !didFinish else { return }
        didFinish = true
        close()
        onCancelled?()
    }

    // MARK: - Coordinate conversion

    static func localRect(for globalRect: CGRect?, on screen: NSScreen) -> CGRect? {
        guard let globalRect else { return nil }
        let local = CGRect(
            x: globalRect.minX - screen.frame.minX,
            y: globalRect.minY - screen.frame.minY,
            width: globalRect.width,
            height: globalRect.height
        )
        let clipped = local.intersection(CGRect(origin: .zero, size: screen.frame.size))
        return clipped.isEmpty ? nil : clipped
    }

    static func globalRect(_ localRect: CGRect, on screen: NSScreen) -> CGRect {
        CGRect(
            x: screen.frame.minX + localRect.minX,
            y: screen.frame.minY + localRect.minY,
            width: localRect.width,
            height: localRect.height
        )
    }
}
