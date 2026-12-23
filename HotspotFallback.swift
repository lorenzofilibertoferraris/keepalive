import Foundation
import AppKit
import Combine
import Network

// "Hotspot Fallback" — when the Mac loses connectivity (no route, or Wi-Fi
// joined but dead, via path monitor + HTTPS probe), it automatically joins
// the hotspot the user picked during onboarding. The password comes from
// the keychain, so the network must have been joined manually once.
// Grace 3 s, retry every 12 s, stops as soon as the Mac is back online.
@MainActor
final class HotspotFallbackManager: ObservableObject {
    static let instance = HotspotFallbackManager()

    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: "hotspotFallbackEnabled") {
        didSet { UserDefaults.standard.set(enabled, forKey: "hotspotFallbackEnabled") }
    }
    // Ordered list of hotspots to try (first = highest priority).
    @Published var ssids: [String] = {
        if let list = UserDefaults.standard.stringArray(forKey: "hotspotSSIDs"), !list.isEmpty {
            return list
        }
        if let single = UserDefaults.standard.string(forKey: "hotspotSSID"), !single.isEmpty {
            return [single]
        }
        return []
    }() {
        didSet { UserDefaults.standard.set(ssids, forKey: "hotspotSSIDs") }
    }
    @Published var statusNote: String? = nil
    private var tryIndex = 0
    private var failCount = 0
    private var promptSpeaking = false

    private nonisolated static func unlockPhrase(_ lang: String) -> String {
        lang == "it" ? "Sblocca l'iPhone e apri la schermata hotspot, così mi connetto!"
                     : "Unlock your iPhone, so I can connect!"
    }

    private var pathSatisfied = true
    private var probeFailures = 0
    private var probeInFlight = false
    private var lastProbeAt = Date.distantPast
    private var isOnline: Bool { pathSatisfied && probeFailures < 2 }
    private static let probeURL = URL(string: "https://captive.apple.com/hotspot-detect.html")!

    private var offlineSince: Date? = nil
    private var lastAttempt = Date.distantPast
    private var attempting = false
    private var timer: Timer? = nil
    private let monitor = NWPathMonitor()
    private let probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 5
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private init() {
        monitor.pathUpdateHandler = { [weak self] p in
            let ok = p.status == .satisfied
            Task { @MainActor in self?.pathSatisfied = ok }
        }
        monitor.start(queue: DispatchQueue(label: "keepalive.hotspot-path"))
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = 1
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        statusNote = nil
        offlineSince = nil
        tryIndex = 0
        HeartbeatManager.instance.beat()
    }

    func addSSID(_ s: String) {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !ssids.contains(t) else { return }
        ssids.append(t)
    }

    func removeSSID(_ s: String) {
        ssids.removeAll { $0 == s }
    }

    /// Known Wi-Fi networks, for the onboarding picker.
    nonisolated static func preferredNetworks() -> [String] {
        guard let dev = wifiDevice(),
              let out = shellOut("/usr/sbin/networksetup", ["-listpreferredwirelessnetworks", dev])
        else { return [] }
        return out.split(separator: "\n").dropFirst()
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func tick() {
        guard enabled, !ssids.isEmpty else { return }
        if pathSatisfied { probe() }
        if isOnline {
            if offlineSince != nil { KLog.log("fallback: back online") }
            if statusNote != nil { statusNote = nil }
            offlineSince = nil
            tryIndex = 0
            failCount = 0
            return
        }
        if offlineSince == nil {
            offlineSince = Date()
            KLog.log("fallback: offline detected (path=\(pathSatisfied), probeFails=\(probeFailures))")
        }
        guard let since = offlineSince,
              Date().timeIntervalSince(since) > 3,
              Date().timeIntervalSince(lastAttempt) > 12,
              !attempting else { return }
        let net = ssids[tryIndex % ssids.count]
        // Already associated to one of the fallback hotspots? Then the dead
        // patch is behind the phone (cellular hiccup) — a re-join would drop
        // the link for seconds and make it worse. Hold off, and only force a
        // re-join after 45 s of continuous silence.
        if let cur = Self.currentSSID(), ssids.contains(cur),
           Date().timeIntervalSince(since) < 45 {
            statusNote = "On “\(cur)” — waiting for it to recover"
            lastAttempt = Date()
            KLog.log("fallback: already on “\(cur)”, holding off re-join (offline \(Int(Date().timeIntervalSince(since)))s)")
            return
        }
        tryIndex += 1
        attempting = true
        lastAttempt = Date()
        statusNote = "Joining “\(net)”…"
        KLog.log("fallback: joining “\(net)”")
        Task.detached {
            let dev = Self.wifiDevice() ?? "en0"
            _ = Self.shellOut("/usr/sbin/networksetup", ["-setairportpower", dev, "on"])
            let out = Self.shellOut("/usr/sbin/networksetup", ["-setairportnetwork", dev, net]) ?? "error"
            let failed = out.localizedCaseInsensitiveContains("fail")
                || out.localizedCaseInsensitiveContains("error")
                || out.localizedCaseInsensitiveContains("not find")
            await MainActor.run {
                self.attempting = false
                let detail = out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160)
                KLog.log(failed ? "fallback: join “\(net)” FAILED: \(detail)" : "fallback: join “\(net)” ok")
                self.statusNote = failed ? "Can't find “\(net)” — unlock the phone" : nil
                if failed { self.attemptFailed() } else { self.failCount = 0 }
            }
        }
    }

    private func probe() {
        let now = Date()
        guard !probeInFlight, now.timeIntervalSince(lastProbeAt) >= 4 else { return }
        probeInFlight = true
        lastProbeAt = now
        let task = probeSession.dataTask(with: Self.probeURL) { [weak self] _, response, error in
            let ok = error == nil && response != nil
            Task { @MainActor in
                guard let self else { return }
                self.probeInFlight = false
                self.probeFailures = ok ? 0 : self.probeFailures + 1
            }
        }
        task.resume()
    }

    nonisolated static func currentSSID() -> String? {
        guard let dev = wifiDevice(),
              let out = shellOut("/usr/sbin/networksetup", ["-getairportnetwork", dev]),
              !out.localizedCaseInsensitiveContains("not associated"),
              let r = out.range(of: ": ")
        else { return nil }
        let s = out[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private nonisolated static func wifiDevice() -> String? {
        guard let out = shellOut("/usr/sbin/networksetup", ["-listallhardwareports"]) else { return nil }
        let lines = out.split(separator: "\n").map(String.init)
        for (i, l) in lines.enumerated() where l.contains("Wi-Fi") {
            if i + 1 < lines.count, let d = lines[i+1].split(separator: " ").last {
                return String(d)
            }
        }
        return nil
    }

    private nonisolated static func shellOut(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }
}


extension HotspotFallbackManager {
    // A failed join usually means the iPhone stopped advertising its hotspot
    // (locked and idle). Nothing can wake it from here, so ask out loud —
    // once on the first failure, again on the fifth.
    func attemptFailed() {
        failCount += 1
        guard failCount == 1 || failCount == 5, !promptSpeaking else { return }
        promptSpeaking = true
        let lang = UserDefaults.standard.string(forKey: "alertLanguage") ?? "en"
        Task.detached {
            OfflineAlertManager.shout(Self.unlockPhrase(lang))
            await MainActor.run { self.promptSpeaking = false }
        }
    }
}
