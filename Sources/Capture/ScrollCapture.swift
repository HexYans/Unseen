import CoreGraphics
import Foundation

/// All row positions use the exported document's coordinate system, from its top.
final class ScrollPreviewFrame: Sendable {
    struct Piece: Sendable {
        let image: CGImage
        let top: Int
        let rows: Int
    }

    let documentSize: CGSize
    let pieces: [Piece]
    private let rasterWidth: Int
    private let rasterHeight: Int

    fileprivate init(width: Int, height: Int, fitting rasterSize: CGSize, pieces: [Piece]) {
        rasterWidth = Int(rasterSize.width)
        rasterHeight = Int(rasterSize.height)
        documentSize = CGSize(width: width, height: height)
        self.pieces = pieces
    }

    /// The review view uses one image for its annotations and mosaic base.
    static func make(from image: CGImage, size: CGSize) -> ScrollPreviewFrame? {
        guard let fit = fittedSize(width: image.width, height: image.height, size: size),
              let thumbnail = thumbnail(image, width: Int(fit.width), height: Int(fit.height)) else { return nil }
        return ScrollPreviewFrame(width: image.width, height: image.height, fitting: fit,
                                  pieces: [Piece(image: thumbnail, top: 0, rows: image.height)])
    }

    fileprivate static func fittedSize(width: Int, height: Int, size: CGSize) -> CGSize? {
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1 else { return nil }
        let scale = min(1, size.width / CGFloat(width), size.height / CGFloat(height))
        return CGSize(width: max(1, (CGFloat(width) * scale).rounded()),
                      height: max(1, (CGFloat(height) * scale).rounded()))
    }

    fileprivate static func thumbnail(_ image: CGImage, width: Int, height: Int? = nil) -> CGImage? {
        let h = height ?? max(1, Int((CGFloat(image.height) * CGFloat(width) / CGFloat(image.width)).rounded()))
        if image.width == width, image.height == h { return image }
        guard let context = ScrollStitchStore.makeContext(width: width, height: h, source: image) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: h))
        return context.makeImage()
    }

    fileprivate static func render(
        _ pieces: [Piece], top: Int, rows: Int, width: Int, height: Int
    ) -> CGImage? {
        guard let first = pieces.first,
              let context = ScrollStitchStore.makeContext(width: width, height: height, source: first.image) else { return nil }
        context.interpolationQuality = .high
        // Each strip shares the document's scale. Snapping each one to pixel
        // edges separately shifts text when dozens of rows fit in one pixel.
        context.setShouldAntialias(false)
        for piece in pieces {
            let upper = CGFloat(piece.top - top) * CGFloat(height) / CGFloat(rows)
            let lower = CGFloat(piece.top + piece.rows - top) * CGFloat(height) / CGFloat(rows)
            context.draw(piece.image, in: CGRect(x: 0, y: CGFloat(height) - lower, width: CGFloat(width), height: lower - upper))
        }
        return context.makeImage()
    }

    /// Used by offscreen renderers that need a single bitmap. Live panels reuse the pieces directly.
    func rasterized() -> CGImage? {
        if pieces.count == 1, let image = pieces.first?.image,
           image.width == rasterWidth, image.height == rasterHeight { return image }
        return Self.render(pieces, top: 0, rows: Int(documentSize.height), width: rasterWidth, height: rasterHeight)
    }
}

enum ScrollStitcher {
    static let sampleColumns = 180
    static let profileSampleRows = 96
    static let minimumOverlap = 20
    static let differenceTolerance = 12
    static let maximumOutputHeight = 60_000
    // Reserve at most 384 MiB for the final 8-bit RGBA bitmap. Source strips
    // are retained during composition and use a comparable amount of memory.
    static let maximumOutputPixels = 96 * 1024 * 1024

    static func heightLimit(forWidth width: Int) -> Int {
        min(maximumOutputHeight, maximumOutputPixels / max(1, width))
    }

    /// Draw a small nearest-neighbour raster instead of decoding and copying
    /// every full-resolution pixel several times per sample. Height and row
    /// indices stay in capture pixels, including on Retina displays.
    struct SampledRaster {
        let width: Int
        let height: Int
        let columnCount: Int
        let bytes: [UInt8]

        init?(_ image: CGImage) {
            width = image.width
            height = image.height
            guard width > 0, height > 0 else { return nil }
            let count = min(width, ScrollStitcher.sampleColumns)
            columnCount = count
            var buffer = [UInt8](repeating: 0, count: height * count * 4)
            let rendered = buffer.withUnsafeMutableBytes { storage -> Bool in
                guard
                    let context = CGContext(
                        data: storage.baseAddress, width: count, height: image.height,
                        bitsPerComponent: 8, bytesPerRow: count * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    )
                else { return false }
                context.interpolationQuality = .none
                context.setBlendMode(.copy)
                context.draw(image, in: CGRect(x: 0, y: 0, width: count, height: image.height))
                return true
            }
            guard rendered else { return nil }
            bytes = buffer
        }

        func differs(from other: SampledRaster, at i: Int) -> Bool {
            for channel in i..<(i + 3)
            where abs(Int(bytes[channel]) - Int(other.bytes[channel])) > ScrollStitcher.differenceTolerance {
                return true
            }
            return false
        }
    }

    static func colourSpace(for image: CGImage) -> CGColorSpace {
        image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
    }

    /// A compositing transition can expose a solid frame before the selected
    /// window has rendered. Probe once more while the page is still covered.
    static func isUniformPreview(_ image: CGImage) -> Bool {
        let side = 16
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        for i in stride(from: 4, to: side * side * 4, by: 4) {
            for channel in 0..<3 where abs(Int(pixels[i + channel]) - Int(pixels[channel])) > 2 { return false }
        }
        return true
    }

    static func profileShift(previous: SampledRaster, next: SampledRaster) -> Int? {
        guard previous.width == next.width, previous.height == next.height else { return nil }
        return ScrollStitchMatcher.profileShift(
            previous, next, columns: Array(0..<next.columnCount), body: 0..<next.height)
    }

    /// Offline overlap for a precomposed document and one incoming viewport.
    static func overlap(existing: CGImage, next: CGImage, maxSearch: Int) -> Int {
        guard existing.width == next.width, existing.height >= next.height, maxSearch > 0,
            let tail = existing.cropping(
                to: CGRect(x: 0, y: existing.height - next.height, width: next.width, height: next.height)),
            let a = SampledRaster(tail), let b = SampledRaster(next),
            let alignment = ScrollStitchMatcher.align(a, b), alignment.shift >= 0
        else { return 0 }
        if alignment.shift == 0 { return min(maxSearch, next.height) }
        let overlap = next.height - alignment.shift
        return overlap <= maxSearch ? overlap : 0
    }

    /// The offline import also supports disjoint images as explicit segments.
    /// Interactive sessions only extend a document when frames can be placed.
    static func stitch(frames: [CGImage]) -> CGImage {
        var segments: [CGImage] = []
        var session = ScrollAutoStitcher()
        var finishedHeight = 0
        for image in frames {
            if let first = segments.first ?? session.store?.latestImage, first.width != image.width { continue }
            if session.consume(image) == .rejected, let segment = session.image {
                guard finishedHeight + segment.height + image.height <= maximumOutputHeight else { break }
                segments.append(segment)
                finishedHeight += segment.height
                session = ScrollAutoStitcher()
                _ = session.consume(image)
            }
            if finishedHeight + session.height >= maximumOutputHeight { break }
        }
        if let last = session.image { segments.append(last) }
        if segments.count == 1 { return segments[0] }
        if let first = segments.first,
            let result = ScrollStitchStore.compose(
                segments, width: first.width,
                height: min(maximumOutputHeight, segments.reduce(0) { $0 + $1.height }))
        {
            return result
        }
        return CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            .makeImage()!
    }
}

/// Committed scanlines followed by the visible part of the most recent
/// viewport. Each advance moves the seam *inside* the matched scrolling body.
/// Consequently the first header and last footer each appear exactly once.
final class ScrollStitchStore: @unchecked Sendable {
    let width: Int
    let firstFrameHeight: Int
    private(set) var height: Int
    private(set) var latestImage: CGImage
    private var latestStart = 0
    private var latestEnd: Int
    private var strips: [CGImage] = []
    private var cachedImage: CGImage?
    private var cachedPreview: (size: CGSize, frame: ScrollPreviewFrame)?
    private var overview = Overview()

    var grew: Bool { height > firstFrameHeight }

    init?(_ first: CGImage) {
        guard first.width > 0, first.height > 0,
            first.height <= ScrollStitcher.heightLimit(forWidth: first.width)
        else { return nil }
        width = first.width
        height = first.height
        firstFrameHeight = first.height
        latestImage = first
        latestEnd = first.height
    }

    @discardableResult
    func append(_ next: CGImage, droppingTop overlap: Int, body: Range<Int>? = nil) -> Int? {
        let advance = next.height - overlap
        let accepted = min(advance, ScrollStitcher.heightLimit(forWidth: width) - height)
        guard next.width == width, next.height == firstFrameHeight, accepted > 0, overlap >= 0
        else { return nil }

        // Both the old cut and the new cut must be inside the visible body.
        // A cut never goes back into pixels frozen by an earlier sample.
        let visible = body ?? 0..<firstFrameHeight
        let lower = max(visible.lowerBound, latestStart - advance)
        let upper = visible.upperBound - advance
        guard lower <= upper else { return nil }
        let nextStart = (lower + upper) / 2
        let oldCut = nextStart + advance
        if oldCut > latestStart {
            guard
                let crop = latestImage.cropping(
                    to: CGRect(x: 0, y: latestStart, width: width, height: oldCut - latestStart)),
                let strip = Self.materialize(crop)
            else { return nil }
            strips.append(strip)
        }
        latestImage = next
        latestStart = nextStart
        latestEnd = next.height - (advance - accepted)
        height += accepted
        cachedImage = nil
        cachedPreview = nil
        return accepted
    }

    private static func materialize(_ image: CGImage) -> CGImage? {
        // CGImage.cropping keeps the whole source allocation alive. Copy only
        // the committed strip so one-pixel advances do not retain full screens.
        guard let context = makeContext(width: image.width, height: image.height, source: image) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    fileprivate static func makeContext(width: Int, height: Int, source: CGImage) -> CGContext? {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: ScrollStitcher.colourSpace(for: source),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.setBlendMode(.copy)
        context?.interpolationQuality = .none
        return context
    }

    private func tail() -> CGImage? {
        if latestStart == 0, latestEnd == latestImage.height { return latestImage }
        return latestImage.cropping(
            to: CGRect(x: 0, y: latestStart, width: width, height: latestEnd - latestStart))
    }

    func composed() -> CGImage? {
        if let cachedImage { return cachedImage }
        guard let tail = tail() else { return nil }
        if strips.isEmpty { return tail }
        cachedImage = Self.compose(strips + [tail], width: width, height: height)
        return cachedImage
    }

    fileprivate static func compose(_ images: [CGImage], width: Int, height: Int) -> CGImage? {
        guard let first = images.first, let context = makeContext(width: width, height: height, source: first)
        else { return nil }
        var top = 0
        for image in images {
            context.draw(
                image, in: CGRect(x: 0, y: height - top - image.height, width: width, height: image.height))
            top += image.height
        }
        return context.makeImage()
    }

    /// A strip is rasterized once. Batch tiny strips before sealing approximately
    /// one viewport per layer, so one-pixel wheel deltas also keep the layer count small.
    private struct Overview {
        typealias Piece = ScrollPreviewFrame.Piece
        var fitting: CGSize = .zero
        var stripCount = 0
        var rows = 0
        var sealed: [Piece] = []
        var blocks: [Piece] = []
        var pending: [Piece] = []

        mutating func add(_ strip: CGImage, width: Int, sourceWidth: Int, chunkRows: Int) -> Bool {
            guard let image = ScrollPreviewFrame.thumbnail(strip, width: width) else { return false }
            pending.append(Piece(image: image, top: rows, rows: strip.height))
            rows += strip.height
            stripCount += 1
            let chunkTop = blocks.first?.top ?? pending[0].top
            let seal = rows - chunkTop >= chunkRows
            if pending.count >= 8 || seal {
                guard let block = merge(pending, width: width, sourceWidth: sourceWidth) else { return false }
                blocks.append(block)
                pending.removeAll(keepingCapacity: true)
            }
            if blocks.count >= 8 || seal {
                guard let chunk = merge(blocks, width: width, sourceWidth: sourceWidth) else { return false }
                sealed.append(chunk)
                blocks.removeAll(keepingCapacity: true)
            }
            return true
        }

        private func merge(_ pieces: [Piece], width: Int, sourceWidth: Int) -> Piece? {
            guard let first = pieces.first, let last = pieces.last else { return nil }
            if pieces.count == 1 { return first }
            let count = last.top + last.rows - first.top
            let h = max(1, Int((CGFloat(count * width) / CGFloat(sourceWidth)).rounded()))
            guard let image = ScrollPreviewFrame.render(pieces, top: first.top, rows: count,
                                                         width: width, height: h) else { return nil }
            return Piece(image: image, top: first.top, rows: count)
        }
    }

    func makePreviewFrame(size: CGSize) -> ScrollPreviewFrame? {
        if let cachedPreview, cachedPreview.size == size { return cachedPreview.frame }
        guard let fit = ScrollPreviewFrame.fittedSize(width: width, height: height, size: size),
              let tail = tail() else { return nil }
        // A long document can fit into just a few display pixels across. Keep
        // subpixel detail for compositing those fragments at fractional row positions.
        let fittedWidth = Int(fit.width)
        let w = min(width, max(fittedWidth, min(160, 2 * fittedWidth)))
        guard let thumbnail = ScrollPreviewFrame.thumbnail(tail, width: w) else { return nil }
        // Every existing fragment was sampled at least as sharply as the current
        // fit: the document only grows. A bigger preview lane can need more detail.
        if size.width > overview.fitting.width || size.height > overview.fitting.height {
            overview = Overview()
        }
        overview.fitting = size
        for strip in strips[overview.stripCount...] {
            guard overview.add(strip, width: w, sourceWidth: width, chunkRows: max(1, firstFrameHeight * 19 / 20)) else {
                overview = Overview()
                return nil
            }
        }
        let latest = ScrollPreviewFrame.Piece(image: thumbnail, top: overview.rows, rows: tail.height)
        let frame = ScrollPreviewFrame(width: width, height: height, fitting: fit,
                                       pieces: overview.sealed + overview.blocks + overview.pending + [latest])
        cachedPreview = (size, frame)
        return frame
    }
}

struct ScrollAutoStitcher {
    static let noGrowthLimit = 3

    enum Outcome: Equatable {
        case first
        case appended(rows: Int)
        case stationary, retraced, rejected
    }

    private(set) var store: ScrollStitchStore?
    private(set) var frameCount = 0
    private(set) var noGrowthStreak = 0
    private(set) var lastOverlap = 0
    private(set) var reachedHeightLimit = false
    /// Positions are relative to the first frame and can be negative on retrace.
    private(set) var frameTop = 0
    private struct Viewport {
        let top: Int
        let raster: ScrollStitcher.SampledRaster
    }
    private var reference: Viewport?
    private var frontier: Viewport?
    // Keep sparse, known positions for a rapid reverse scroll. These only hold
    // the sampled columns, within a separate 4 MiB budget.
    private var checkpoints: [Viewport] = []
    private var lastMeasuredBody: Range<Int>?
    private var learnedBody: Range<Int>?
    var height: Int { store?.height ?? 0 }
    var grew: Bool { store?.grew ?? false }
    var image: CGImage? { store?.composed() }

    mutating func consume(_ frame: CGImage) -> Outcome {
        frameCount += 1
        guard frame.height <= ScrollStitcher.heightLimit(forWidth: frame.width) else {
            reachedHeightLimit = store == nil
            return .rejected
        }
        if reachedHeightLimit { return .rejected }
        if let store, frame.width != store.width || frame.height != store.firstFrameHeight { return .rejected }
        guard let next = ScrollStitcher.SampledRaster(frame) else { return .rejected }
        guard let store, let reference, let frontier else {
            guard let first = ScrollStitchStore(frame) else { return .rejected }
            store = first
            let origin = Viewport(top: 0, raster: next)
            self.reference = origin
            self.frontier = origin
            saveCheckpoint(origin)
            reachedHeightLimit = first.height == ScrollStitcher.heightLimit(forWidth: frame.width)
            return .first
        }
        guard let (top, alignment) = locate(next, relativeTo: reference, frontier: frontier) else {
            noGrowthStreak = 0
            return .rejected
        }
        if top == frameTop {
            noGrowthStreak += 1
            return .stationary
        }
        let placed = Viewport(top: top, raster: next)
        let advance = top - frontier.top
        if advance > 0 {
            let overlap = frame.height - advance
            guard let added = store.append(frame, droppingTop: overlap, body: alignment.body) else {
                noGrowthStreak = 0
                return .rejected
            }
            reachedHeightLimit = store.height >= ScrollStitcher.heightLimit(forWidth: frame.width)
            if alignment.body == lastMeasuredBody, alignment.body.count >= frame.height / 2 {
                learnedBody = alignment.body
            }
            lastMeasuredBody = alignment.body
            self.frontier = placed
            saveCheckpoint(placed)
            lastOverlap = overlap
            noGrowthStreak = 0
            frameTop = top
            self.reference = placed
            return .appended(rows: added)
        }
        frameTop = top
        self.reference = placed
        noGrowthStreak = 0
        return .retraced
    }

    private func locate(_ next: ScrollStitcher.SampledRaster, relativeTo reference: Viewport,
                        frontier: Viewport) -> (Int, ScrollStitchMatcher.Alignment)? {
        func match(_ view: Viewport) -> ScrollStitchMatcher.Alignment? {
            if let learnedBody, learnedBody != 0..<next.height,
               let aligned = ScrollStitchMatcher.align(view.raster, next, within: learnedBody) { return aligned }
            return ScrollStitchMatcher.align(view.raster, next)
        }
        if let aligned = match(reference) { return (reference.top + aligned.shift, aligned) }
        if reference.top != frontier.top, let aligned = match(frontier) {
            return (frontier.top + aligned.shift, aligned)
        }
        var recovered: (top: Int, alignment: ScrollStitchMatcher.Alignment)?
        for anchor in checkpoints.reversed() where anchor.top != reference.top && anchor.top != frontier.top {
            guard let aligned = ScrollStitchMatcher.align(anchor.raster, next, within: learnedBody, exactOnly: true)
            else { continue }
            let top = anchor.top + aligned.shift
            // A distant historical view can only establish a retrace. New
            // pixels always need an overlapping path to the current document.
            guard top <= frontier.top else { continue }
            if let recovered, recovered.top != top { return nil }
            recovered = (top, aligned)
        }
        return recovered
    }

    private mutating func saveCheckpoint(_ viewport: Viewport) {
        guard viewport.top - (checkpoints.last?.top ?? -viewport.raster.height) >= max(1, viewport.raster.height / 2)
        else { return }
        let limit = min(8, (4 * 1024 * 1024) / max(1, viewport.raster.bytes.count))
        guard limit >= 2 else { return }
        // Preserve the first known position even after the rest have expired.
        if checkpoints.count == limit { checkpoints.remove(at: 1) }
        checkpoints.append(viewport)
    }

    func makePreview(size: CGSize) -> ScrollPreviewFrame? { store?.makePreviewFrame(size: size) }
}
