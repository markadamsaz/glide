import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Glide ▸ Phone: turn on phone control, see Tailscale's state, pair a phone with a QR code, revoke phones.
struct PhonePane: View {
    @ObservedObject var s = Settings.shared
    @ObservedObject var ts = Tailscale.shared
    @ObservedObject var server = RemoteServer.shared
    @State private var code: RemoteAuth.PairingCode?
    @State private var devices: [RemoteAuth.Device] = []
    @State private var tick = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Phone").font(.system(size: 22, weight: .semibold))
                    Text("Watch your Mac and talk to Glide from your iPhone, anywhere. It goes only through your own Tailscale network, never the public internet or your Wi‑Fi.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                card {
                    Toggle(isOn: $s.remoteEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow phone control").font(.headline)
                            Text(s.remoteEnabled
                                 ? (server.connected.isEmpty ? "On. No phone connected right now." : "Connected: \(Set(server.connected.values).sorted().joined(separator: ", "))")
                                 : "Off. Paired phones can't connect until you turn this on.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    if let e = server.lastError { Text("Couldn't start: \(e)").font(.caption).foregroundStyle(.red) }
                }
                card { tailscaleSection }
                card { pairingSection }
                card { devicesSection }
                VStack(alignment: .leading, spacing: 6) {
                    Text("How it stays safe").font(.headline)
                    bullet("Glide listens only on this Mac (127.0.0.1). Tailscale carries it to your phone over HTTPS, and only for your own Tailscale account.")
                    bullet("Each phone has its own secret key. Only a fingerprint of it is kept here, and Revoke cuts the phone off at once.")
                    bullet("Your phone asks Glide in words, exactly like talking to it here. The same safety limits and \"Needs your OK\" checks apply.")
                    bullet("While a phone is connected your Mac stays awake. Glide never unlocks your Mac or types your password.")
                }
                .font(.callout)
            }
            .padding(24)
        }
        .onAppear { reload(); Tailscale.shared.refresh() }
        .onReceive(timer) { now in
            tick = now
            if let c = code, c.expires < now { code = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .glideRemotePaired)) { _ in code = nil; reload() }
    }

    // MARK: sections

    @ViewBuilder private var tailscaleSection: some View {
        HStack(spacing: 10) {
            Circle().fill(tsColor).frame(width: 10, height: 10)
            Text("Tailscale").font(.headline)
            Text(tsLabel).foregroundStyle(.secondary)
            Spacer()
            Button("Check again") { Tailscale.shared.refresh() }.controlSize(.small)
        }
        switch ts.state {
        case .notInstalled, .unknown:
            VStack(alignment: .leading, spacing: 4) {
                Text("Tailscale isn't installed on this Mac. To set it up:").font(.callout)
                step("1", "Install Tailscale from tailscale.com/download (or the Mac App Store) and sign in.")
                step("2", "Install Tailscale on your iPhone from the App Store and sign in with the same account.")
                step("3", "In the Tailscale admin console ▸ DNS, turn on MagicDNS and HTTPS Certificates.")
                step("4", "Come back here and click Check again.")
            }
        case .loggedOut, .stopped:
            Text("Open Tailscale from the menu bar and \(ts.state == .loggedOut ? "log in" : "connect"), then click Check again.").font(.callout)
        case .connected:
            if let url = ts.url {
                HStack {
                    Text(url).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    if s.remoteEnabled {
                        Label(ts.serving ? "Shared on your tailnet" : "Not shared yet", systemImage: ts.serving ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .font(.caption).foregroundStyle(ts.serving ? .green : .orange)
                    }
                }
                if s.remoteEnabled && !ts.serving, let link = ts.serveEnableLink {
                    Text("Turn on Serve for your tailnet once (it stays private to your devices, nothing goes public), then tap Try again.")
                        .font(.caption)
                    HStack {
                        Link("Turn on Serve", destination: link).controlSize(.small)
                        Button("Try again") { Tailscale.shared.startServe() }.controlSize(.small)
                    }
                } else if s.remoteEnabled && !ts.serving {
                    Text("Glide couldn't run tailscale serve\(ts.serveError.map { ": \($0)" } ?? ""). In Terminal, run:").font(.caption)
                    Text(ts.serveCommand).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .padding(6).background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    Button("Try again") { Tailscale.shared.startServe() }.controlSize(.small)
                }
                Text("Signed in as \(ts.login). Only that account can open Glide.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var pairingSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Pair a phone").font(.headline)
                Text("Scan the code with your iPhone's Camera. It opens Glide in Safari; add it to your Home Screen and open it from there.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(code == nil ? "Pair a phone" : "New code") { code = RemoteServer.shared.auth.newPairingCode() }
                .buttonStyle(.borderedProminent).tint(GlideColor.blue)
                .disabled(!s.remoteEnabled || RemoteServer.shared.pairingBase == nil)
        }
        if !s.remoteEnabled {
            Text("Turn on Allow phone control first.").font(.caption).foregroundStyle(.secondary)
        } else if RemoteServer.shared.pairingBase == nil {
            Text("Connect Tailscale first: the phone reaches your Mac through it.").font(.caption).foregroundStyle(.secondary)
        }
        if let c = code, let base = RemoteServer.shared.pairingBase {
            let url = "\(base)/?pair=\(c.code)"
            HStack(alignment: .center, spacing: 20) {
                if let img = Self.qr(url) {
                    Image(nsImage: img).interpolation(.none).resizable().frame(width: 180, height: 180)
                        .padding(10).background(RoundedRectangle(cornerRadius: 14).fill(.white))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Or type this code in Glide on your phone:").font(.caption).foregroundStyle(.secondary)
                    Text("\(c.code.prefix(4))-\(c.code.suffix(4))")
                        .font(.system(size: 30, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                    let left = max(0, Int(c.expires.timeIntervalSince(tick)))
                    Text("Works once, for \(left / 60):\(String(format: "%02d", left % 60)) more.").font(.caption).foregroundStyle(.secondary)
                    Button("Cancel") { RemoteServer.shared.auth.cancelPairing(); code = nil }.controlSize(.small)
                }
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder private var devicesSection: some View {
        Text("Paired phones").font(.headline)
        if devices.isEmpty {
            Text("None yet.").font(.callout).foregroundStyle(.secondary)
        } else {
            ForEach(devices) { d in
                HStack {
                    Image(systemName: "iphone").foregroundStyle(GlideColor.blue)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(d.name)
                            if server.connected.values.contains(d.name) {
                                Text("connected").font(.caption2.weight(.semibold)).foregroundStyle(.green)
                            }
                        }
                        Text("Paired \(d.created.formatted(date: .abbreviated, time: .omitted)) · last seen \(d.lastSeen.map { $0.formatted(.relative(presentation: .named)) } ?? "never")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Revoke", role: .destructive) { RemoteServer.shared.revoke(d.id); reload() }.controlSize(.small)
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: helpers

    private var tsLabel: String {
        switch ts.state {
        case .unknown: return "checking…"
        case .notInstalled: return "not installed"
        case .stopped: return "not connected"
        case .loggedOut: return "logged out"
        case .connected: return "connected"
        }
    }
    private var tsColor: Color {
        switch ts.state { case .connected: return .green; case .loggedOut, .stopped: return .orange; default: return .secondary }
    }
    private func reload() { devices = RemoteServer.shared.auth.deviceList.sorted { $0.created > $1.created } }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10, content: c)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
    }
    private func bullet(_ t: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) { Text("•").foregroundStyle(GlideColor.blue); Text(t).foregroundStyle(.secondary) }
    }
    private func step(_ n: String, _ t: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) { Text(n + ".").bold(); Text(t) }.font(.callout)
    }

    static func qr(_ s: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(s.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: out.extent.width, height: out.extent.height))
    }
}
