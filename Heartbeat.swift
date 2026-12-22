import Foundation
import AppKit
import SwiftUI
import Combine
import CoreImage

// "iPhone alerts" — the Mac can't tell anyone it's offline (it's offline),
// so it does the opposite: while enabled it sends a heartbeat every 30 s to
// a tiny backend. If beats stop while Keep Awake is ON (the Mac can't be
// asleep, so it must be offline), the backend pushes a notification to the
// paired iPhone: "unlock me so the Mac can join your hotspot".
@MainActor
final class HeartbeatManager: ObservableObject {
    static let instance = HeartbeatManager()

    nonisolated private static let endpoint = URL(string: "https://sxctppvdiokqnfurerxy.supabase.co/functions/v1/keepalive-beat")!
    static let pairingBase = "https://lorenzofilibertoferraris.github.io/keepalive/phone/"

    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: "phoneAlertsEnabled") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "phoneAlertsEnabled")
            if enabled { beat() }
        }
    }

    let deviceId: String
    var pairingURL: URL { URL(string: "\(Self.pairingBase)?d=\(deviceId)")! }

    @Published var pairedCount: Int = UserDefaults.standard.integer(forKey: "pairedCount") {
        didSet { UserDefaults.standard.set(pairedCount, forKey: "pairedCount") }
    }
    var isPaired: Bool { pairedCount > 0 }

    private var timer: Timer? = nil
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        return URLSession(configuration: cfg)
    }()

    private init() {
        if let id = UserDefaults.standard.string(forKey: "deviceId") {
            deviceId = id
        } else {
            let id = UUID().uuidString.lowercased()
            UserDefaults.standard.set(id, forKey: "deviceId")
            deviceId = id
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.beat() }
        }
        timer?.tolerance = 5
        beat()
    }

    // Clean shutdown/quit: tell the server "not keeping awake anymore" so
    // the sudden silence is NOT read as an offline Mac (no false alert when
    // the user deliberately turns the Mac off). Waits briefly for delivery.
    nonisolated func goodbye() {
        guard UserDefaults.standard.bool(forKey: "phoneAlertsEnabled"),
              let id = UserDefaults.standard.string(forKey: "deviceId") else { return }
        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 2
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "action": "beat", "device": id, "keepAwake": false, "fallback": false,
        ])
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 2)
    }

    // Register the device row server-side even before the iPhone-alerts
    // toggle is on, so the pairing code resolves right away.
    func ensureRegistered() { postBeat() }

    func beat() {
        guard enabled else { return }
        postBeat()
    }

    private func postBeat() {
        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "action": "beat",
            "device": deviceId,
            "name": Host.current().localizedName ?? "Mac",
            "keepAwake": KeepAwakeManager.instance.active,
            "fallback": HotspotFallbackManager.instance.enabled,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        session.dataTask(with: req) { data, _, _ in
            guard let data,
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let n = j["paired"] as? Int else { return }
            Task { @MainActor in HeartbeatManager.instance.pairedCount = n }
        }.resume()
    }
}

// MARK: - Pairing window (QR + link)

struct PairingView: View {
    let url: URL
    @State private var testResult: String? = nil

    var body: some View {
        VStack(spacing: 14) {
            Text("Pair your iPhone").font(.system(size: 20, weight: .bold))
            VStack(alignment: .leading, spacing: 5) {
                Label("Scan the QR with the iPhone camera", systemImage: "1.circle.fill")
                Label("In Safari: Share → Add to Home Screen", systemImage: "2.circle.fill")
                Label("Open Keepalive from the Home Screen and tap Enable notifications", systemImage: "3.circle.fill")
            }
            .font(.system(size: 12)).foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
            .fixedSize(horizontal: false, vertical: true)
            if let qr = Self.qrImage(for: url.absoluteString) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable().frame(width: 220, height: 220)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 10) {
                VStack(spacing: 2) {
                Text("Pairing code").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                Text(String(HeartbeatManager.instance.deviceId.prefix(6)).uppercased())
                    .font(.system(size: 24, weight: .bold, design: .monospaced))
                    .kerning(2)
                    .lineLimit(1)
                    .fixedSize()
            }
            Button("Copy link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
                Button("Send test notification") { sendTest() }
            }
            .controlSize(.small)
            if let r = testResult {
                Text(r).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text("You'll be notified on the iPhone when the Mac goes offline with Keep Awake on.")
                .multilineTextAlignment(.center)
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(26)
        .frame(width: 370)
        .onAppear { HeartbeatManager.instance.ensureRegistered() }
    }

    private func sendTest() {
        testResult = "Sending…"
        var req = URLRequest(url: URL(string: "https://sxctppvdiokqnfurerxy.supabase.co/functions/v1/keepalive-beat")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "action": "test", "device": HeartbeatManager.instance.deviceId,
        ])
        URLSession.shared.dataTask(with: req) { data, _, _ in
            var msg = "Network error — try again"
            if let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let paired = j["paired"] as? Int ?? 0
                let sent = j["sent"] as? Int ?? 0
                msg = paired == 0 ? "No iPhone paired yet — scan the QR first"
                    : "Sent to \(sent) of \(paired) paired iPhone(s) — check the phone"
            }
            DispatchQueue.main.async { testResult = msg }
        }.resume()
    }

    static func qrImage(for string: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
