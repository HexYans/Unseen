import AppKit

/// One screen's window stack, expressed in overlay coordinates. Reading and
/// measuring windows only needs Core Graphics; neither operation needs AppKit's event thread.
struct OverlayWindowStack: Sendable {
    let candidates: [WindowCandidate]
    let menubarHeights: Set<Int>
    let visibleIDs: Set<CGWindowID>

    static func read(screenFrame: CGRect, primaryHeight: CGFloat) -> Self? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        var pickCandidates: [WindowCandidate] = []
        var menubarHeights: Set<Int> = []

        for info in raw {
            guard
                let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                let windowID = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                let quartz = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary)
            else { continue }

            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let windowName = info[kCGWindowName as String] as? String ?? ""

            // iShot's pass 1: the real menu bar heights.
            if layer == 24, windowName == "Menubar",
               owner == "Window Server" || owner == "WindowServer" {
                menubarHeights.insert(Int(quartz.height.rounded()))
            }

            // Quartz window bounds are top-left global; this view is
            // bottom-left local to its screen.
            let local = CGRect(
                x: quartz.minX - screenFrame.minX,
                y: primaryHeight - quartz.maxY - screenFrame.minY,
                width: quartz.width,
                height: quartz.height
            )
            guard local.intersects(CGRect(origin: .zero, size: screenFrame.size)) else { continue }

            pickCandidates.append(WindowCandidate(
                windowNumber: Int(windowID),
                bounds: local,
                layer: layer,
                ownerPID: ownerPID,
                ownerName: owner,
                windowName: windowName,
                isOwnedBySelf: ownerPID == ownPID
            ))
        }

        let ids = raw.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        return Self(candidates: pickCandidates, menubarHeights: menubarHeights, visibleIDs: Set(ids))
    }
}

/// A layered window's reported frame can cover the entire display (e.g. the
/// Dock). Its actual visible content requires measuring a bitmap. Keep those
/// measurements and the WindowServer list off the pointer's drawing path.
actor WindowHoverPicker {
    struct Result: Sendable {
        let stack: OverlayWindowStack
        let readAt: TimeInterval
        let target: WindowPick?
    }

    private let read: @Sendable (CGRect, CGFloat) -> OverlayWindowStack?
    private let measure: @Sendable (WindowCandidate) -> WindowContentProbe
    private let clock: @Sendable () -> TimeInterval
    private var stack: OverlayWindowStack?
    private var readAt: TimeInterval = -.infinity
    private var probes: [Int: WindowContentProbe] = [:]

    init(read: @escaping @Sendable (CGRect, CGFloat) -> OverlayWindowStack? = OverlayWindowStack.read,
         measure: @escaping @Sendable (WindowCandidate) -> WindowContentProbe = ScreenCapture.measureWindowContent,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.read = read
        self.measure = measure
        self.clock = clock
    }

    func pick(at point: CGPoint, screenFrame: CGRect, primaryHeight: CGFloat,
              ownWindows: Set<Int>) -> Result? {
        guard !Task.isCancelled else { return nil }
        let now = clock()
        if now - readAt >= 0.25 {
            readAt = now
            stack = read(screenFrame, primaryHeight)
            probes.removeAll(keepingCapacity: true)
        }
        guard let stack else { return nil }
        let result = WindowPicker.pick(at: point, candidates: stack.candidates,
                                       ownPID: ProcessInfo.processInfo.processIdentifier,
                                       ownCapturableWindowNumbers: ownWindows, screenHeight: screenFrame.height,
                                       menubarHeights: stack.menubarHeights) { candidate in
            if let measured = probes[candidate.windowNumber] { return measured }
            let measured = measure(candidate)
            probes[candidate.windowNumber] = measured
            return measured
        }
        return Result(stack: stack, readAt: readAt, target: result.pick)
    }
}
