import CoreGraphics

/// Match two viewport-sized rasters. The search never scales with the length
/// of the document accumulated so far.
enum ScrollStitchMatcher {
    struct Alignment {
        /// A positive shift means the user scrolled down.
        let shift: Int
        /// Unobscured rows, in viewport coordinates. Pick a seam in this range
        /// on both sides of the match to omit fixed toolbars and footers.
        let body: Range<Int>
    }

    typealias Raster = ScrollStitcher.SampledRaster

    static func align(_ previous: Raster, _ next: Raster, within learnedBody: Range<Int>? = nil,
                      exactOnly: Bool = false) -> Alignment? {
        guard previous.width == next.width, previous.height == next.height else { return nil }
        let height = next.height
        let full = learnedBody ?? 0..<height
        guard full.lowerBound >= 0, full.upperBound <= height, !full.isEmpty else { return nil }
        if previous.bytes == next.bytes { return Alignment(shift: 0, body: full) }

        // Detect persistent sidebars independently of the horizontal bars.
        // Requiring a few changed rows keeps a blinking caret from turning a
        // fixed sidebar into a source of motion.
        var changedInColumn = [Int](repeating: 0, count: next.columnCount)
        var changedInRow = [Int](repeating: 0, count: height)
        let columnCount = next.columnCount
        for y in full {
            for x in 0..<columnCount where previous.differs(from: next, at: (y * columnCount + x) * 4) {
                changedInColumn[x] += 1
                changedInRow[y] += 1
            }
        }
        let columns = changedInColumn.indices.filter { changedInColumn[$0] >= max(2, height / 150) }
        guard let top = full.first(where: { changedInRow[$0] > 0 }),
            let bottom = full.last(where: { changedInRow[$0] > 0 }),
            !columns.isEmpty
        else { return Alignment(shift: 0, body: full) }
        let body = top..<(bottom + 1)
        if body.count >= ScrollStitcher.minimumOverlap {
            let left = rowHashes(previous, columns: columns, body: body)
            let right = rowHashes(next, columns: columns, body: body)
            switch exactShift(left, right) {
            case .matched(let shift):
                return Alignment(shift: shift, body: body)
            case .ambiguous:
                return nil
            case .unmatched:
                // A transient popover, sticky banner or animation can cover
                // one end of the viewport. Match the unobscured part and
                // place the seam inside that same part of both frames.
                let trim = body.count / 3
                var unobscured: Alignment?
                if trim >= ScrollStitcher.minimumOverlap {
                    let ranges = [trim..<body.count, 0..<(body.count - trim)]
                    for range in ranges {
                        guard case .matched(let shift) = exactShift(Array(left[range]), Array(right[range])),
                              shift != 0, range.count - abs(shift) >= max(60, body.count / 5)
                        else { continue }
                        if let unobscured, unobscured.shift != shift { return nil }
                        let visible = (body.lowerBound + range.lowerBound)..<(body.lowerBound + range.upperBound)
                        unobscured = unobscured ?? Alignment(shift: shift, body: visible)
                    }
                    if let unobscured { return unobscured }
                }
                // Animation in one sidebar can change the hash of every row.
                // Two independent column groups can still locate the document.
                if columns.count >= 12 {
                    var votes: [Int: Int] = [:]
                    for band in 0..<3 {
                        let first = band * columns.count / 3
                        let end = (band + 1) * columns.count / 3
                        let strip = Array(columns[first..<end])
                        let old = rowHashes(previous, columns: strip, body: body)
                        let new = rowHashes(next, columns: strip, body: body)
                        if case .matched(let shift) = exactShift(old, new) {
                            votes[shift, default: 0] += 1
                        }
                    }
                    if let winner = votes.first(where: { $0.value >= 2 }) {
                        return Alignment(shift: winner.key, body: body)
                    }
                }
                if exactOnly { return nil }
                if let shift = landmarkShift(previous, next, columns: columns, body: body) {
                    return Alignment(shift: shift, body: body)
                }
                if let shift = profileShift(previous, next, columns: columns, body: body) {
                    return Alignment(shift: shift, body: body)
                }
            }
        }
        // Local repaints such as a blinking caret or a fading scrollbar are
        // stillness. An unplaceable moving frame must stay recoverable.
        let changed = changedInRow.reduce(0, +)
        if changed <= max(4, height * columnCount / 500) {
            return Alignment(shift: 0, body: full)
        }
        return nil
    }

    /// Antialiasing, a fading scrollbar or a color-profile conversion can
    /// perturb every RGB hash. Look for distinctive rows on either side of a
    /// visible transition, then verify their spatial pattern across the overlap.
    /// The row comparison follows iShot's six-level luminance tolerance.
    private static func landmarkShift(_ a: Raster, _ b: Raster, columns: [Int], body: Range<Int>) -> Int? {
        // Ignore the outer 20 capture pixels on each side of the moving content.
        // Narrow selections still use their complete width.
        let inset = 20 * a.columnCount / a.width
        let inner = columns.count > 2 * inset + 8 ? Array(columns.dropFirst(inset).dropLast(inset)) : columns
        let count = min(16, inner.count)
        let rows = body.count
        guard count >= 4, rows >= ScrollStitcher.minimumOverlap else { return nil }
        let sample = (0..<count).map { inner[($0 * (inner.count - 1)) / (count - 1)] }
        func luminance(_ frame: Raster) -> [UInt8] {
            var result = [UInt8]()
            result.reserveCapacity(rows * count)
            for y in body {
                for x in sample {
                    let p = (y * frame.columnCount + x) * 4
                    let r = Int(frame.bytes[p]), g = Int(frame.bytes[p + 1]), b = Int(frame.bytes[p + 2])
                    result.append(UInt8((77 * r + 150 * g + 29 * b) >> 8))
                }
            }
            return result
        }
        let left = luminance(a), right = luminance(b)
        func sameRow(_ p: [UInt8], _ y: Int, _ q: [UInt8], _ z: Int) -> Bool {
            let i = y * count, j = z * count
            for x in 0..<count where abs(Int(p[i + x]) - Int(q[j + x])) > 6 { return false }
            return true
        }
        func transitions(_ p: [UInt8]) -> [Int] {
            (1..<rows).filter { !sameRow(p, $0, p, $0 - 1) }
        }
        let old = transitions(left), new = transitions(right)
        guard old.count >= 3, new.count >= 3 else { return nil }
        // Spread lookups over the viewport so a quick wheel can still share
        // landmarks near just one end. Blank paper is never an anchor.
        let step = max(1, new.count / 48)
        var votes: [Int: Int] = [:]
        for index in stride(from: 0, to: new.count, by: step) {
            let y = new[index]
            var offsets: [Int] = []
            for z in old where abs(z - y) <= rows - ScrollStitcher.minimumOverlap && sameRow(left, z, right, y) {
                offsets.append(z - y)
                if offsets.count > 24 { break }
            }
            if offsets.count <= 24 {
                for shift in offsets { votes[shift, default: 0] += 1 }
            }
        }
        var matches: [(shift: Int, score: Double)] = []
        for (shift, votes) in votes.sorted(by: { $0.value > $1.value }).prefix(32) where votes >= 2 {
            let overlap = max(0, -shift)..<min(rows, rows - shift)
            let landmarks = new.filter { overlap.contains($0) }
            guard landmarks.count >= 3 else { continue }
            var agreed = 0, checked = 0
            for index in stride(from: 0, to: landmarks.count, by: max(1, landmarks.count / 64)) {
                let y = landmarks[index]
                checked += 1
                if sameRow(left, y + shift, right, y) { agreed += 1 }
            }
            let score = Double(agreed) / Double(checked)
            if agreed >= 3, score >= 0.88 { matches.append((shift, score)) }
        }
        guard let best = matches.max(by: { $0.score < $1.score }),
              !matches.contains(where: { $0.shift != best.shift && $0.score >= best.score - 0.035 })
        else { return nil }
        return best.shift
    }

    private static func rowHashes(_ raster: Raster, columns: [Int], body: Range<Int>) -> [UInt64] {
        body.map { y in
            var hash: UInt64 = 14_695_981_039_346_656_037
            let start = y * raster.columnCount * 4
            for x in columns {
                let i = start + x * 4
                let color =
                    UInt64(raster.bytes[i]) << 16 | UInt64(raster.bytes[i + 1]) << 8
                    | UInt64(raster.bytes[i + 2])
                hash = (hash ^ color) &* 1_099_511_628_211
            }
            return hash
        }
    }

    private enum ShiftResult {
        case matched(Int), ambiguous, unmatched
    }

    /// Blank rows can agree at any offset. Index transitions into *different*
    /// rows and verify the agreement of the transitions throughout the shared
    /// body. Two good answers on a repeating texture are an ambiguous capture.
    private static func exactShift(_ a: [UInt64], _ b: [UInt64]) -> ShiftResult {
        guard a.count >= ScrollStitcher.minimumOverlap else { return .unmatched }
        var positions: [UInt64: [Int]] = [:]
        for y in 1..<a.count where a[y] != a[y - 1] { positions[a[y], default: []].append(y) }
        var votes: [Int: Int] = [:]
        let limit = a.count - ScrollStitcher.minimumOverlap
        for y in 1..<b.count where b[y] != b[y - 1] {
            // Very common rules offer no positional evidence and could make
            // this index quadratic on a screen of ruled paper.
            guard let rows = positions[b[y]], rows.count <= 48 else { continue }
            for row in rows where abs(row - y) <= limit { votes[row - y, default: 0] += 1 }
        }
        let candidates = votes.filter { $0.value >= 2 }.sorted { $0.value > $1.value }
        var matches: [(shift: Int, agreement: Double)] = []
        for (shift, _) in candidates.prefix(64) {
            let lo = max(0, -shift) + 1
            let hi = min(b.count, a.count - shift)
            var compared = 0
            var equal = 0
            for y in lo..<hi {
                let old = y + shift
                guard a[old] != a[old - 1] || b[y] != b[y - 1] else { continue }
                compared += 1
                if a[old] == b[y] && a[old - 1] == b[y - 1] { equal += 1 }
            }
            guard equal >= 2, compared > 0 else { continue }
            let agreement = Double(equal) / Double(compared)
            if agreement >= 0.84 { matches.append((shift, agreement)) }
        }
        guard let best = matches.max(by: { $0.agreement < $1.agreement }) else { return .unmatched }
        if matches.contains(where: { $0.shift != best.shift && $0.agreement >= best.agreement - 0.035 }) {
            return .ambiguous
        }
        return .matched(best.shift)
    }

    /// Compare row brightness when a fractional scroll changes glyph pixels.
    /// Normalized correlation tolerates a brightness offset. A competing peak
    /// several rows away means the row profile cannot locate this frame.
    static func profileShift(_ a: Raster, _ b: Raster, columns: [Int], body: Range<Int>) -> Int? {
        let count = body.count
        let limit = count - ScrollStitcher.minimumOverlap
        guard limit >= 1, !columns.isEmpty else { return nil }
        func profile(_ raster: Raster) -> [Double] {
            body.map { y in
                var sum = 0
                for x in columns {
                    let i = (y * raster.columnCount + x) * 4
                    sum +=
                        Int(raster.bytes[i]) * 77 + Int(raster.bytes[i + 1]) * 150 + Int(raster.bytes[i + 2])
                        * 29
                }
                return Double(sum) / Double(columns.count * 256)
            }
        }
        let left = profile(a)
        let right = profile(b)
        var peaks: [(shift: Int, value: Double)] = []
        for shift in -limit...limit {
            let lo = max(0, -shift)
            let hi = min(count, count - shift)
            let stride = (hi - lo + ScrollStitcher.profileSampleRows - 1) / ScrollStitcher.profileSampleRows
            var xx = 0.0
            var yy = 0.0
            var xy = 0.0
            var x = 0.0
            var y = 0.0
            var n = 0.0
            for index in Swift.stride(from: lo, to: hi, by: stride) {
                let u = left[index + shift]
                let v = right[index]
                x += u
                y += v
                xx += u * u
                yy += v * v
                xy += u * v
                n += 1
            }
            let vx = xx - x * x / n
            let vy = yy - y * y / n
            guard min(vx, vy) > n else { continue }
            let correlation = (xy - x * y / n) / (vx * vy).squareRoot()
            if correlation >= 0.985 { peaks.append((shift, correlation)) }
        }
        guard let best = peaks.max(by: { $0.value < $1.value }), best.value >= 0.99 else { return nil }
        if peaks.contains(where: { abs($0.shift - best.shift) > 4 && $0.value > best.value - 0.002 }) {
            return nil
        }
        return best.shift
    }
}
