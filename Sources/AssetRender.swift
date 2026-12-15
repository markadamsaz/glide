import AppKit
import SwiftUI

/// `Glide --render-assets <dir>`: exports Glide's real UI as transparent PNGs (stills of each
/// state, plus a 60 fps frame sequence of the blob talking) for demo videos.
enum AssetRender {
    @MainActor
    static func run(dir: String) {
        let out = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        func save<V: View>(_ view: V, _ name: String, scale: CGFloat = 3) {
            let r = ImageRenderer(content: view)
            r.scale = scale
            r.isOpaque = false
            guard let cg = r.cgImage else { print("FAIL \(name)"); return }
            let rep = NSBitmapImageRep(cgImage: cg)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name))
            print("wrote \(name) \(cg.width)x\(cg.height)")
        }

        func ui(_ state: AgentState, level: CGFloat, t: Double, activity: String = "", bubble: String? = nil,
                live: Bool = false, confirm: String? = nil) -> some View {
            let m = HUDModel()
            m.state = state; m.activity = activity; m.confirmText = confirm
            if let bubble { if live { m.heard = bubble } else { m.reply = bubble } }
            return StillUI(m: m, level: level, t: t)
        }

        // Blob alone, big, in each mood.
        let blank = HUDModel()
        save(Blob(model: blank, fixedLevel: 0, fixedState: .idle, fixedTime: 1).frame(width: 300, height: 300), "blob-idle.png")
        save(Blob(model: blank, fixedLevel: 0.85, fixedState: .listening, fixedTime: 1.3).frame(width: 300, height: 300), "blob-talking.png")
        save(Blob(model: blank, fixedLevel: 0.15, fixedState: .acting, fixedTime: 2).frame(width: 300, height: 300), "blob-working.png")

        // Whole UI, the way it sits under the menu bar.
        save(ui(.listening, level: 0.1, t: 1), "ui-listening.png")
        save(ui(.listening, level: 0.8, t: 1.2, bubble: "Open Notes and make a shopping list", live: true), "ui-hearing.png")
        save(ui(.thinking, level: 0, t: 2), "ui-thinking.png")
        save(ui(.acting, level: 0.1, t: 2.4, activity: "Clicking New Note"), "ui-working.png")
        save(ui(.listening, level: 0.2, t: 3, bubble: "Done – your shopping list is in Notes."), "ui-reply.png")
        save(ui(.confirming, level: 0, t: 3, confirm: "Click “Send”?"), "ui-confirm.png")

        // Talking-blob frame sequence: 6 s at 60 fps, loudness from a speech-like envelope.
        let frames = out.appendingPathComponent("blob-talking-frames")
        try? FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        var smooth: CGFloat = 0
        for f in 0..<360 {
            let t = Double(f) / 60
            let syll = max(0, sin(t * 2 * .pi * 3.1)) * (0.55 + 0.45 * sin(t * 1.7))
            let phrase: Double = (t.truncatingRemainder(dividingBy: 2.4) < 1.8) ? 1 : 0.05
            let target = CGFloat(max(0, min(1, syll * phrase)))
            smooth += (target - smooth) * (target > smooth ? 0.5 : 0.1)
            let r = ImageRenderer(content: Blob(model: blank, fixedLevel: smooth, fixedState: .listening, fixedTime: 100 + t)
                .frame(width: 240, height: 240))
            r.scale = 2; r.isOpaque = false
            if let cg = r.cgImage {
                try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?
                    .write(to: frames.appendingPathComponent(String(format: "f%04d.png", f)))
            }
        }
        print("wrote 360 frames")
    }
}

/// The top UI with a fixed voice level and clock, for stills.
private struct StillUI: View {
    @ObservedObject var m: HUDModel
    let level: CGFloat
    let t: Double
    var body: some View {
        VStack(spacing: 4) {
            Blob(model: m, fixedLevel: level, fixedState: m.state, fixedTime: t).frame(width: 66, height: 66)
            StatusPill(m: m, glass: false)
            if let c = m.confirmText {
                Text(c + "   Cancel   Go ahead ⌘↩").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .padding(12).background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.88)))
            } else if !m.heard.isEmpty || !m.reply.isEmpty {
                Text(m.heard.isEmpty ? m.reply : "“\(m.heard)”")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(m.heard.isEmpty ? Color.white : Color.white.opacity(0.72))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Color.black.opacity(0.86)))
            }
        }
        .padding(16)
    }
}
