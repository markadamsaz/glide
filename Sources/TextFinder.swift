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
