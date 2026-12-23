import Foundation
import AppKit
import Combine
import Network
import CryptoKit

// "Offline Alert" — watches the Mac's real connectivity (NWPathMonitor for
// "no route at all" + an HTTPS probe for "Wi-Fi joined but dead"). When
// offline for ~5 s a voice speaks up at 70% output volume (previous volume
// and mute restored), up to 3 times, 5 minutes apart; when connectivity
// returns after an alert it announces the recovery once. The system voice
// is used (System Settings → Accessibility → Read & Speak → System voice).
//
// "Low Battery Alert" (separate toggle): one announcement when the battery
// drops below 20% on battery power; re-arms above 20%.
@MainActor
final class OfflineAlertManager: ObservableObject {
    static let instance = OfflineAlertManager()

    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: "offlineAlertEnabled") {
        didSet { UserDefaults.standard.set(enabled, forKey: "offlineAlertEnabled") }
    }
    @Published var batteryEnabled: Bool = UserDefaults.standard.bool(forKey: "batteryAlertEnabled") {
        didSet { UserDefaults.standard.set(batteryEnabled, forKey: "batteryAlertEnabled") }
    }
    @Published var statusNote: String? = nil

    // Alert language: English by default, Italian selectable.
    @Published var language: String = UserDefaults.standard.string(forKey: "alertLanguage") ?? "en" {
        didSet { UserDefaults.standard.set(language, forKey: "alertLanguage") }
    }

    private nonisolated static func offlinePhrase(_ lang: String) -> String {
        lang == "it" ? "Hey, guarda che sono offline!" : "Hey, I'm offline!"
    }
    private nonisolated static func backOnlinePhrase(_ lang: String) -> String {
        lang == "it" ? "Tranquillo, sono tornato online!" : "I'm back online!"
    }
    private nonisolated static func batteryPhrase(_ lang: String) -> String {
        lang == "it" ? "Ehi, guarda che ho la batteria scarica, mettimi in carica il prima possibile!"
                     : "Hey, my battery is low, plug me in as soon as you can!"
    }

    private static let maxShouts = 3
    private static let shoutInterval: TimeInterval = 5 * 60
    private static let offlineGrace: TimeInterval = 5
    private static let probeEvery: TimeInterval = 6
    private static let probeURL = URL(string: "https://captive.apple.com/hotspot-detect.html")!
    private static let batteryThreshold = 20
    private static let batteryCheckEvery: TimeInterval = 15

    private var batteryAlerted = false
    private var lastBatteryCheckAt = Date.distantPast

    private var pathSatisfied = true
    private var probeFailures = 0
    private var probeInFlight = false
    private var lastProbeAt = Date.distantPast
    var isOnline: Bool { pathSatisfied && probeFailures < 3 }

    private var armed = false
    private var offlineSince: Date? = nil
    private var shoutsDone = 0
    private var nextShoutAt: Date? = nil
    private var speaking = false

    private var timer: Timer? = nil
    private let pathMonitor = NWPathMonitor()
    private let probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 5
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] p in
            let ok = p.status == .satisfied
            Task { @MainActor in self?.pathSatisfied = ok }
        }
        pathMonitor.start(queue: DispatchQueue(label: "keepalive.path"))
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = 0.5
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        resetEpisode()
        statusNote = nil
        if !on { armed = false }
        if on, NSEvent.modifierFlags.contains(.option), !speaking {
            statusNote = "Preview…"
            speaking = true
            let lang = language
            Task.detached {
                Self.shout(Self.offlinePhrase(lang))
                await MainActor.run {
                    self.speaking = false
                    if self.statusNote == "Preview…" { self.statusNote = nil }
                }
            }
        }
    }

    func setBatteryEnabled(_ on: Bool) {
        batteryEnabled = on
        batteryAlerted = false
        lastBatteryCheckAt = .distantPast
        if on, NSEvent.modifierFlags.contains(.option), !speaking {
            speaking = true
            let lang = language
            Task.detached {
                Self.shout(Self.batteryPhrase(lang))
                await MainActor.run { self.speaking = false }
            }
        }
    }

    private var lastEpisodeEndedAt = Date.distantPast

    private func resetEpisode() {
        lastEpisodeEndedAt = Date()
        offlineSince = nil
        shoutsDone = 0
        nextShoutAt = nil
    }

    private func tick() {
        if batteryEnabled { checkBattery() }
        guard enabled else { return }
        if pathSatisfied { probe() }

        if isOnline {
            armed = true
            if offlineSince != nil {
                let announced = shoutsDone > 0
                KLog.log("alert: back online (announced=\(announced))")
                resetEpisode()
                statusNote = nil
                if announced, !speaking {
                    speaking = true
                    let lang = language
                    Task.detached {
                        Self.shout(Self.backOnlinePhrase(lang))
                        await MainActor.run { self.speaking = false }
                    }
                }
            }
            return
        }
        guard armed else { return }
        if offlineSince == nil {
            offlineSince = Date()
            shoutsDone = 0
            // A fresh drop right after recovering is flapping (cellular
            // hiccups on a hotspot): give it 20 s to settle before speaking.
            let flapping = Date().timeIntervalSince(lastEpisodeEndedAt) < 60
            nextShoutAt = Date().addingTimeInterval(flapping ? 20 : Self.offlineGrace)
            KLog.log("alert: offline episode start (flapping=\(flapping))")
        }
        guard let due = nextShoutAt, Date() >= due,
              shoutsDone < Self.maxShouts, !speaking else { return }
        speaking = true
        shoutsDone += 1
        KLog.log("alert: speaking offline #\(shoutsDone)")
        nextShoutAt = shoutsDone < Self.maxShouts
            ? Date().addingTimeInterval(Self.shoutInterval) : nil
        let fmt = DateFormatter(); fmt.dateFormat = "HH:mm"
        statusNote = "Offline since \(fmt.string(from: offlineSince ?? Date())) — alerted \(shoutsDone)×"
        let lang = language
        Task.detached {
            Self.shout(Self.offlinePhrase(lang))
            await MainActor.run { self.speaking = false }
        }
    }

    private func checkBattery() {
        let now = Date()
        guard now.timeIntervalSince(lastBatteryCheckAt) >= Self.batteryCheckEvery else { return }
        lastBatteryCheckAt = now
        guard let (percent, onBattery) = Self.readBattery() else { return }
        if percent > Self.batteryThreshold { batteryAlerted = false; return }
        guard percent < Self.batteryThreshold, onBattery, !batteryAlerted else { return }
        guard !speaking else { lastBatteryCheckAt = .distantPast; return }
        batteryAlerted = true
        speaking = true
        let lang = language
        Task.detached {
            Self.shout(Self.batteryPhrase(lang))
            await MainActor.run { self.speaking = false }
        }
    }

    nonisolated static func readBattery() -> (percent: Int, onBattery: Bool)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "batt"]
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8),
              let m = out.range(of: #"(\d+)%"#, options: .regularExpression) else { return nil }
        let pct = Int(out[m].dropLast()) ?? 100
        return (pct, out.contains("discharging"))
    }

    private func probe() {
        let now = Date()
        guard !probeInFlight, now.timeIntervalSince(lastProbeAt) >= Self.probeEvery else { return }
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

    // Speaks with the bundled cloned-voice clip when one exists for the
    // phrase (Application Support/Keepalive/voice first, then the app
    // bundle's Resources/voice), else falls back to the system voice.
    nonisolated static func shout(_ phrase: String) {
        let prevVolume = osascript("output volume of (get volume settings)")
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let wasMuted = osascript("output muted of (get volume settings)")?.contains("true") ?? false
        _ = osascript("set volume without output muted")
        _ = osascript("set volume output volume 70")
        if let wav = cachedVoice(for: phrase) {
            _ = run("/usr/bin/afplay", [wav])
        } else {
            _ = run("/usr/bin/say", [phrase])
        }
        if let v = prevVolume { _ = osascript("set volume output volume \(v)") }
        if wasMuted { _ = osascript("set volume with output muted") }
    }

    private nonisolated static func cachedVoice(for phrase: String) -> String? {
        let digest = Insecure.SHA1.hash(data: Data(phrase.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let name = "voice-\(String(hex.prefix(12))).wav"
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let local = appSupport.appendingPathComponent("Keepalive/voice/\(name)").path
            if fm.fileExists(atPath: local) { return local }
            // Shared with OnAir on this Mac
            let onair = appSupport.appendingPathComponent("OnAir/voice/\(name)").path
            if fm.fileExists(atPath: onair) { return onair }
        }
        if let bundled = Bundle.main.path(forResource: String(name.dropLast(4)), ofType: "wav", inDirectory: "voice") {
            return bundled
        }
        return nil
    }

    private nonisolated static func osascript(_ script: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }

    private nonisolated static func run(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardError = Pipe()
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
