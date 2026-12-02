import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// One display stream per selection. The stitcher pulls the newest complete
/// surface, so a busy matcher never makes the compositor queue obsolete frames.
final class ScrollStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.hexyans.unseen.scroll.frames", qos: .userInteractive)
    private let crop: CGRect
    private let wake: @Sendable () -> Void
    // Accessed only on queue. The detached CGImage can outlive the stream.
    private var latest: CVPixelBuffer?
    private var cached: CGImage?
    private var stopped = false

    init(crop: CGRect, wake: @escaping @Sendable () -> Void) {
        self.crop = crop
        self.wake = wake
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return }
        receive(status, buffer: sample.imageBuffer)
    }

    /// Called on the output queue, including by the offscreen replay.
    func receive(_ status: SCFrameStatus, buffer: CVPixelBuffer?) {
        guard !stopped else { return }
        switch status {
        case .complete:
            guard let buffer else { return }
            latest = buffer
            cached = nil
        case .blank, .suspended, .stopped:
            latest = nil
            cached = nil
            if status == .stopped { stopped = true }
        default:
            return
        }
        wake()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { self.receive(.stopped, buffer: nil) }
    }

    func image() async -> CGImage? {
        await withCheckedContinuation { completion in
            queue.async {
                if self.cached == nil, let surface = self.latest {
                    self.cached = Self.copyPixels(surface, crop: self.crop)
                    self.latest = nil
                }
                completion.resume(returning: self.cached)
            }
        }
    }

    /// Make the stitched rows independent of WindowServer's small IOSurface pool.
    /// A cropped CGImage backed by the original pool would eventually stop delivery.
    private static func copyPixels(_ buffer: CVPixelBuffer, crop: CGRect) -> CGImage? {
        let x = Int(crop.minX), y = Int(crop.minY)
        let width = Int(crop.width), height = Int(crop.height)
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              x >= 0, y >= 0, width > 0, height > 0,
              x + width <= CVPixelBufferGetWidth(buffer), y + height <= CVPixelBufferGetHeight(buffer),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let sourceStride = CVPixelBufferGetBytesPerRow(buffer)
        let stride = width * 4
        let size = stride * height
        guard let storage = malloc(size) else { return nil }
        let source = base.advanced(by: y * sourceStride + x * 4)
        if stride == sourceStride {
            memcpy(storage, source, size)
        } else {
            for row in 0..<height {
                memcpy(storage.advanced(by: row * stride), source.advanced(by: row * sourceStride), stride)
            }
        }
        guard let provider = CGDataProvider(dataInfo: nil, data: storage, size: size, releaseData: { _, bytes, _ in
            free(UnsafeMutableRawPointer(mutating: bytes))
        }) else {
            free(storage)
            return nil
        }
        let space = CVImageBufferGetColorSpace(buffer)?.takeUnretainedValue() ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                       space: space, bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

final class ScrollFrameStream {
    private let stream: SCStream
    private let output: ScrollStreamOutput

    private init(_ stream: SCStream, output: ScrollStreamOutput) {
        self.stream = stream
        self.output = output
    }

    @MainActor static func start(_ request: ScreenCapture.AreaRequest,
                      wake: @escaping @Sendable () -> Void) async throws -> ScrollFrameStream {
        let output = ScrollStreamOutput(crop: request.crop, wake: wake)
        let config = request.configuration
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let stream = SCStream(filter: request.filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
        try await stream.startCapture()
        return ScrollFrameStream(stream, output: output)
    }

    @MainActor func image() async -> CGImage? { await output.image() }

    deinit {
        stream.stopCapture(completionHandler: { _ in })
    }
}
