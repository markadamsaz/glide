import AppKit
import CoreImage
import ScreenCaptureKit

/// Keeps a live video stream of the main display (minus Glide's own windows) and hands out
/// the newest frame instantly, so looking at the screen never costs a capture round trip.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "glide.capture", qos: .userInteractive)
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var latestAt: CFAbsoluteTime = 0
    private let ci = CIContext(options: [.useSoftwareRenderer: false])

    /// Main display bounds in global points (top-left origin, as CGEvent and AX use).
    private(set) var displayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private(set) var imageSize: CGSize = .zero
    var isRunning: Bool { stream != nil }

    func start(width: Int, fps: Int) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw NSError(domain: "Glide", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"])
        }
        let me = ProcessInfo.processInfo.processIdentifier
        let mine = content.applications.filter { $0.processID == me }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])

        let w = min(width, display.width)
        let h = Int((Double(w) * Double(display.height) / Double(display.width)).rounded())
        let cfg = SCStreamConfiguration()
        cfg.width = w
        cfg.height = h
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        cfg.queueDepth = 4

        displayBounds = CGDisplayBounds(display.displayID)
        imageSize = CGSize(width: w, height: h)
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
        clearLatest()
    }

    private func clearLatest() { lock.lock(); latest = nil; latestAt = 0; lock.unlock() }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let pb = sb.imageBuffer else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = atts.first?[.status] as? Int, let st = SCFrameStatus(rawValue: raw), st != .complete {
            return // idle/blank frames: keep the last real one
        }
        lock.lock(); latest = pb; latestAt = CFAbsoluteTimeGetCurrent(); lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("Glide capture stopped: \(error.localizedDescription)")
        guard stream === self.stream else { return }   // a late call from a stream already replaced: leave the new one alone
        self.stream = nil
        clearLatest()   // no frame is better than a stale one: Glide would keep acting on a picture of the past
        Log.write("screen capture stopped: \(error.localizedDescription)")
    }

    /// When the newest frame arrived (changes only when the screen does). For Glide Remote.
    var frameTime: CFAbsoluteTime { lock.lock(); defer { lock.unlock() }; return latestAt }

    /// The newest frame scaled down to at most `maxWidth` pixels, as JPEG (for Glide Remote).
    func scaledJPEG(maxWidth: Int, quality: Double, context: CIContext) -> (data: Data, w: Int, h: Int)? {
        lock.lock(); let pb = latest; lock.unlock()
        guard let pb else { return nil }
        var img = CIImage(cvPixelBuffer: pb)
        let w = img.extent.width
        if CGFloat(maxWidth) < w {
            let s = CGFloat(maxWidth) / w
            img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let d = context.jpegRepresentation(of: img, colorSpace: cs,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality]) else { return nil }
        return (d, Int(img.extent.width.rounded()), Int(img.extent.height.rounded()))
    }

    /// A tiny brightness fingerprint of the newest frame (48×30 samples), to tell whether a click changed the page.
    func signature() -> [UInt8]? {
        lock.lock(); let pb = latest; lock.unlock()
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let cols = 48, rows = 30
        var out = [UInt8](repeating: 0, count: cols * rows)
        let p = base.assumingMemoryBound(to: UInt8.self)
        for j in 0..<rows {
            let y = min(h - 1, (j * h + h / 2) / rows)
            for i in 0..<cols {
                let x = min(w - 1, (i * w + w / 2) / cols)
                let o = y * row + x * 4   // BGRA
                out[j * cols + i] = UInt8((Int(p[o]) + Int(p[o + 1]) * 2 + Int(p[o + 2])) / 4)
            }
        }
        return out
    }

    /// Share of fingerprint samples that changed noticeably (0…1).
    static func change(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var n = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 24 { n += 1 }
        return Double(n) / Double(a.count)
    }

    /// Seconds since the screen last changed.
    var quietFor: Double {
        lock.lock(); defer { lock.unlock() }
        return latestAt == 0 ? 0 : CFAbsoluteTimeGetCurrent() - latestAt
    }

    /// Waits until the screen stops changing (or `maxWait` passes).
    func waitForSettle(min minWait: Double, quiet: Double, max maxWait: Double) async {
        let start = CFAbsoluteTimeGetCurrent()
        try? await Task.sleep(nanoseconds: UInt64(minWait * 1e9))
        // "No new frame at all" never happens on a screen with a spinner, a blinking caret, a video or an animated
        // badge: every step then waited the full maxWait (1 s in the Dec 16 log). So the screen also counts as
        // settled once its brightness fingerprint has barely changed (under ~0.4% of samples) for `quiet` seconds.
        var prev = signature()
        var stableSince = CFAbsoluteTimeGetCurrent()
        while CFAbsoluteTimeGetCurrent() - start < maxWait, quietFor < quiet {
            try? await Task.sleep(nanoseconds: 25_000_000)
            let now = CFAbsoluteTimeGetCurrent()
            guard let cur = signature() else { continue }
            if let p = prev, Self.change(p, cur) <= 0.004 {
                if now - stableSince >= quiet { return }
            } else {
                prev = cur; stableSince = now
            }
        }
    }

    func latestCGImage() -> CGImage? {
        lock.lock(); let pb = latest; lock.unlock()
        guard let pb else { return nil }
        let img = CIImage(cvPixelBuffer: pb)
        return ci.createCGImage(img, from: img.extent)
    }

    func latestJPEG(quality: Double) -> Data? {
        lock.lock(); let pb = latest; lock.unlock()
        guard let pb else { return nil }
        let img = CIImage(cvPixelBuffer: pb)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        return ci.jpegRepresentation(of: img, colorSpace: cs,
                                     options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
    }

    // MARK: coordinate mapping (image pixels <-> global points)
    // "Model units" are what the model sees and gives back: screenshot pixels, or a 0–1000 grid when `grid` is on
    // (Gemini models are trained to point on a 0–1000 grid and do it far more accurately than in pixels).
    var grid = false
    var scale: CGFloat { imageSize.width > 0 ? imageSize.width / displayBounds.width : 1 }   // real pixels per point
    var unitSize: CGSize { grid ? CGSize(width: 1000, height: 1000) : imageSize }
    var sx: CGFloat { grid ? 1000 / max(1, displayBounds.width) : scale }    // model units per point, across
    var sy: CGFloat { grid ? 1000 / max(1, displayBounds.height) : scale }   // and down
    func toGlobal(_ p: CGPoint) -> CGPoint {
        CGPoint(x: displayBounds.minX + p.x / sx, y: displayBounds.minY + p.y / sy)
    }
    func toImage(_ r: CGRect) -> CGRect {
        CGRect(x: (r.minX - displayBounds.minX) * sx, y: (r.minY - displayBounds.minY) * sy,
               width: r.width * sx, height: r.height * sy)
    }
    /// A box in real screenshot pixels (e.g. from text recognition) in model units.
    func pixelsToModel(_ r: CGRect) -> CGRect {
        toImage(CGRect(x: displayBounds.minX + r.minX / scale, y: displayBounds.minY + r.minY / scale,
                       width: r.width / scale, height: r.height / scale))
    }
    func toImage(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - displayBounds.minX) * sx, y: (p.y - displayBounds.minY) * sy)
    }

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }
    static func requestPermission() { CGRequestScreenCaptureAccess() }
}
