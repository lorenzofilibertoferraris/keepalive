import Foundation
import AppKit
import Combine
import Network

// "Hotspot Fallback" — when the Mac loses connectivity (no route, or Wi-Fi
// joined but dead, via path monitor + HTTPS probe), it automatically joins
// the hotspot the user picked during onboarding. The password comes from
// the keychain, so the network must have been joined manually once.
// Grace 10 s (macOS usually rejoins a known Wi-Fi by itself, and a join
// attempt in that window can knock it off again), retry every 12 s, stops as
// soon as the Mac is back online.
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

    private var promptedThisEpisode = false

    // macOS only reports "Could not find network": it can't tell a locked
    // phone from a hotspot that is off, so the phrase must not guess.
    private nonisolated static func notFoundPhrase(_ lang: String) -> String {
        lang == "it" ? "Non trovo il tuo hotspot, controlla l'iPhone!"
                     : "I can't find your hotspot, check your iPhone!"
    }

    private var pathSatisfied = true
    // macOS flags Personal Hotspot links as expensive. Used instead of the
    // SSID, which networksetup no longer reports on recent macOS versions.
    private var onHotspot = false
    private var probeFailures = 0
    private var probeInFlight = false
    private var lastProbeAt = Date.distantPast
    private var isOnline: Bool { pathSatisfied && probeFailures < 2 }
    private static let probeURL = URL(string: "https://captive.apple.com/hotspot-detect.html")!

    private var offlineSince: Date? = nil
    private var lastAttempt = Date.distantPast
    private var attempting = false
    private var join: JoinCommand? = nil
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
            let hotspot = ok && p.isExpensive && p.usesInterfaceType(.wifi)
            Task { @MainActor in
                self?.pathSatisfied = ok
                self?.onHotspot = hotspot
                if hotspot { self?.stopJoin() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "keepalive.hotspot-path"))
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = 1
    }

    // networksetup can keep working for seconds after the link is already up,
    // then report failure; the link has been seen dropping right after that.
    // Once connected, end the command so it can't touch the connection.
    private func stopJoin() {
        guard let join, join.cancel() else { return }
        KLog.log("fallback: connected (hotspot=\(onHotspot)), stopping the join command")
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        if !on { _ = join?.cancel() }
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
            stopJoin()
            if offlineSince != nil { KLog.log("fallback: back online (hotspot=\(onHotspot))") }
            if statusNote != nil { statusNote = nil }
            offlineSince = nil
            tryIndex = 0
            failCount = 0
            promptedThisEpisode = false
            return
        }
        if offlineSince == nil {
            offlineSince = Date()
            KLog.log("fallback: offline detected (path=\(pathSatisfied), probeFails=\(probeFailures))")
        }
        guard let since = offlineSince,
              Date().timeIntervalSince(since) > 10,
              Date().timeIntervalSince(lastAttempt) > 12,
              !attempting else { return }
        let net = ssids[tryIndex % ssids.count]
        // Already on a hotspot: the outage is behind the phone (cellular
        // hiccup) and a re-join would only drop the link. Leave Wi-Fi alone.
        if onHotspot {
            statusNote = "On your hotspot — waiting for it to recover"
            lastAttempt = Date()
            KLog.log("fallback: already on a hotspot, leaving Wi-Fi alone (offline \(Int(Date().timeIntervalSince(since)))s)")
            return
        }
        tryIndex += 1
        attempting = true
        lastAttempt = Date()
        statusNote = "Joining “\(net)”…"
        KLog.log("fallback: joining “\(net)”")
        let command = JoinCommand()
        join = command
        Task.detached {
            let dev = Self.wifiDevice() ?? "en0"
            _ = Self.shellOut("/usr/sbin/networksetup", ["-setairportpower", dev, "on"])
            let out = command.run(device: dev, network: net)
            let failed = out.localizedCaseInsensitiveContains("fail")
                || out.localizedCaseInsensitiveContains("error")
                || out.localizedCaseInsensitiveContains("not find")
            await MainActor.run {
                self.attempting = false
                self.join = nil
                guard !command.isCancelled else { return }
                let detail = out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160)
                KLog.log(failed ? "fallback: join “\(net)” FAILED: \(detail)" : "fallback: join “\(net)” ok")
                guard failed else {
                    self.statusNote = nil
                    self.failCount = 0
                    return
                }
                // networksetup takes several seconds to give up; by then the
                // Mac may be back online, or in a new outage.
                guard !self.isOnline, self.offlineSince == since else {
                    KLog.log("fallback: late failure ignored")
                    return
                }
                self.statusNote = "Can't find “\(net)” — check your iPhone"
                self.attemptFailed(offlineFor: Date().timeIntervalSince(since))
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

// One `networksetup` join that can be ended early, from any thread.
private final class JoinCommand: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private var cancelled = false

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Returns true the first time only.
    func cancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return false }
        cancelled = true
        if process.isRunning { process.terminate() }
        return true
    }

    func run(device: String, network: String) -> String {
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = ["-setairportnetwork", device, network]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        lock.lock()
        guard !cancelled else { lock.unlock(); return "cancelled" }
        do { try process.run() } catch { lock.unlock(); return "error" }
        lock.unlock()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? "error"
    }
}

extension HotspotFallbackManager {
    // Speak once per outage, and only when it is clearly not a blip.
    func attemptFailed(offlineFor seconds: TimeInterval) {
        failCount += 1
        guard failCount >= 3, seconds >= 45,
              !promptedThisEpisode, !promptSpeaking else { return }
        promptedThisEpisode = true
        promptSpeaking = true
        KLog.log("fallback: speaking hotspot prompt")
        let lang = UserDefaults.standard.string(forKey: "alertLanguage") ?? "en"
        Task.detached {
            OfflineAlertManager.shout(Self.notFoundPhrase(lang))
            await MainActor.run { self.promptSpeaking = false }
        }
    }
}
