import CoreImage
import Vision

/// On-device text recognition on the latest screen frame, so the model gets exact boxes for
/// visible words (for drawing around them or clicking text that has no accessibility label).
enum TextFinder {
    struct Hit { let text: String; let box: CGRect } // box in screenshot pixels, top-left origin

    static func find(_ query: String, in image: CGImage, max: Int = 6) -> [Hit] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([req])
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let q = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var hits: [Hit] = []
        for obs in req.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            let line = cand.string
            guard let r = line.lowercased().range(of: q) else { continue }
            // Box of just the matching words when Vision can give it, else the whole line.
            let sub = line.index(line.startIndex, offsetBy: line.lowercased().distance(from: line.lowercased().startIndex, to: r.lowerBound))
            let subEnd = line.index(sub, offsetBy: line.lowercased().distance(from: r.lowerBound, to: r.upperBound))
            let nb = (try? cand.boundingBox(for: sub..<subEnd))?.boundingBox ?? obs.boundingBox
            let box = CGRect(x: nb.minX * W, y: (1 - nb.maxY) * H, width: nb.width * W, height: nb.height * H)
            hits.append(Hit(text: line, box: box))
            if hits.count >= max { break }
        }
        return hits
    }
}

extension TextFinder {
    /// The words of the button or link at a point (screenshot pixels), read with on-device text recognition.
    /// Used when a click has no accessibility label (common in web apps), so Send/Save buttons can't slip past the gates.
    static func near(_ p: CGPoint, in image: CGImage, scale: CGFloat) -> String? {
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let box = CGRect(x: p.x - 150 * scale, y: p.y - 30 * scale, width: 300 * scale, height: 60 * scale)
            .intersection(CGRect(x: 0, y: 0, width: W, height: H))
        guard !box.isNull, box.width > 4, box.height > 4, let crop = image.cropping(to: box.integral) else { return nil }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: crop, options: [:]).perform([req])
        let cw = CGFloat(crop.width), ch = CGFloat(crop.height)
        let local = CGPoint(x: p.x - box.integral.minX, y: p.y - box.integral.minY)
        var best: (text: String, d: CGFloat)?
        for obs in req.results ?? [] {
            guard let s = obs.topCandidates(1).first?.string, !s.isEmpty else { continue }
            let b = obs.boundingBox
            let r = CGRect(x: b.minX * cw, y: (1 - b.maxY) * ch, width: b.width * cw, height: b.height * ch)
            let d = r.insetBy(dx: -8 * scale, dy: -8 * scale).contains(local) ? 0 : hypot(r.midX - local.x, r.midY - local.y)
            if d < 60 * scale, best == nil || d < best!.d { best = (s, d) }
        }
        return best.map { String($0.text.prefix(60)) }
    }
}
