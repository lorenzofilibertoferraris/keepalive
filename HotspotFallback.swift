import Foundation
import AppKit
import Combine
import Network

// "Hotspot Fallback" — when the Mac loses connectivity (no route, or Wi-Fi
// joined but dead, via path monitor + HTTPS probe), it gets onto the phone's
// hotspot. macOS goes first (20 s): it can switch an iPhone's hotspot on, an
// app can't. Then Keepalive joins with the saved password, through its helper.
// Without the password or Location permission a join always fails (-3900) and
// drops the link macOS may be making: in that case it never tries.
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
    /// Hotspots whose password is saved (the passwords are in the keychain).
    @Published private(set) var withPassword: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "hotspotsWithPassword") ?? []) {
        didSet { UserDefaults.standard.set(withPassword.sorted(), forKey: "hotspotsWithPassword") }
    }
    /// The helper's Location permission.
    @Published private(set) var allowed = UserDefaults.standard.bool(forKey: "hotspotAllowed") {
        didSet { UserDefaults.standard.set(allowed, forKey: "hotspotAllowed") }
    }
    func isReady(_ ssid: String) -> Bool { allowed && withPassword.contains(ssid) }

    private var failedJoins = 0
    private var pauseFor: TimeInterval = 20
    private var joinedByUs = false
    private var tryIndex = 0
    private var notFoundCount = 0
    private var lastNote = ""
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
    private var lastLook = Date.distantPast
    private var looking = false
    private static let firstLook: TimeInterval = 20
    private static let lookAgain: TimeInterval = 20
    private static let macOSTime: TimeInterval = 60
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
            }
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
        resetEpisode()
        HeartbeatManager.instance.beat()
    }

    func addSSID(_ s: String) {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !ssids.contains(t) else { return }
        ssids.append(t)
    }

    func removeSSID(_ s: String) {
        ssids.removeAll { $0 == s }
        if withPassword.contains(s) { removePassword(for: s) }
    }

    func savePassword(_ password: String, for ssid: String) async -> Bool {
        let ok = await Task.detached { HotspotPasswords.save(password, for: ssid) }.value
        if ok {
            withPassword.insert(ssid)
            failedJoins = 0
            pauseFor = Self.lookAgain
        }
        KLog.log("fallback: hotspot password \(ok ? "saved" : "could NOT be saved")")
        return ok
    }

    func removePassword(for ssid: String) {
        withPassword.remove(ssid)
        Task.detached { HotspotPasswords.remove(for: ssid) }
    }

    /// Shows macOS's question if it hasn't been answered yet.
    func askPermission() async -> String {
        // No answer to a plain check: macOS is blocking the helper (new download).
        var answer = await HotspotHelper.run(["check"], timeout: 12)
        if answer == "not allowed" { answer = await HotspotHelper.run(["ask"], timeout: 125) }
        allowed = answer == "allowed"
        KLog.log("fallback: hotspot permission: \(answer)")
        return answer
    }

    func checkPermission() async {
        let answer = await HotspotHelper.run(["check"], timeout: 15)
        guard ["allowed", "not allowed", "denied"].contains(answer) else { return }
        if allowed != (answer == "allowed") { KLog.log("fallback: hotspot permission: \(answer)") }
        allowed = answer == "allowed"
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

    private func resetEpisode() {
        offlineSince = nil
        tryIndex = 0
        notFoundCount = 0
        failedJoins = 0
        pauseFor = Self.lookAgain
        joinedByUs = false
        lastNote = ""
        promptedThisEpisode = false
    }

    // The same outcome over and over is logged once.
    private func note(_ msg: String) {
        guard msg != lastNote else { return }
        lastNote = msg
        KLog.log("fallback: \(msg)")
    }

    private func tick() {
        guard enabled, !ssids.isEmpty else { return }
        if pathSatisfied { probe() }
        if isOnline {
            // The internet is often back before the helper's answer: wait for
            // it, or its join would be credited to macOS.
            if looking { return }
            if offlineSince != nil {
                let who = !onHotspot ? "" : joinedByUs ? ", joined by Keepalive" : ", joined by macOS or by hand"
                KLog.log("fallback: back online (hotspot=\(onHotspot)\(who))")
                resetEpisode()
            }
            if statusNote != nil { statusNote = nil }
            return
        }
        if offlineSince == nil {
            offlineSince = Date()
            KLog.log("fallback: offline detected (path=\(pathSatisfied), probeFails=\(probeFailures))")
        }
        guard let since = offlineSince, !looking else { return }
        let offlineFor = Date().timeIntervalSince(since)
        guard offlineFor > Self.firstLook,
              Date().timeIntervalSince(lastLook) > pauseFor else { return }
        if onHotspot {      // the outage is behind the phone (cellular hiccup)
            statusNote = "On your hotspot \u{2014} waiting for it to recover"
            lastLook = Date()
            note("already on a hotspot, waiting for it to recover")
            return
        }
        let net = ssids[tryIndex % ssids.count]
        tryIndex += 1
        looking = true
        if isReady(net) {
            statusNote = "Joining \u{201C}\(net)\u{201D}\u{2026}"
            Task { await join(net, since: since) }
        } else {
            Task { await look(for: net, since: since) }
        }
    }

    private func join(_ net: String, since: Date) async {
        defer { looking = false; lastLook = Date() }
        let answer = await HotspotHelper.run(["join", net], timeout: 60)
        guard offlineSince == since else { return }
        let offlineFor = Date().timeIntervalSince(since)
        switch answer {
        case "joined":
            KLog.log("fallback: joined \u{201C}\(net)\u{201D} (offline \(Int(offlineFor))s)")
            joinedByUs = true
            statusNote = "Joined \u{201C}\(net)\u{201D}"
            pauseFor = 30       // time for an address and the phone's data link
        case "already joined":
            note("already on \u{201C}\(net)\u{201D}, waiting for it to recover")
            statusNote = "On your hotspot \u{2014} waiting for it to recover"
            pauseFor = 30
        case "not visible":
            pauseFor = Self.lookAgain
            if !isOnline { notInRange(net, offlineFor: offlineFor) }
        case "not allowed", "denied":
            allowed = false
            statusNote = "Not finished: press Set up\u{2026} in Settings"
            KLog.log("fallback: hotspot permission: \(answer)")
        case "no password":
            withPassword.remove(net)
            statusNote = "Not finished: press Set up\u{2026} in Settings"
            KLog.log("fallback: the saved hotspot password is missing from the keychain")
        default:
            // A failed join drops the link: never hammer.
            failedJoins += 1
            pauseFor = failedJoins == 1 ? 30 : failedJoins == 2 ? 60 : 120
            KLog.log("fallback: join \u{201C}\(net)\u{201D} FAILED: \(answer.prefix(160)); quiet for \(Int(pauseFor))s")
            if !isOnline { statusNote = "Couldn't join \u{201C}\(net)\u{201D} \u{2014} check its password in Settings" }
        }
    }

    private func notInRange(_ net: String, offlineFor: TimeInterval) {
        note("\u{201C}\(net)\u{201D} not in range")
        statusNote = "Can't find \u{201C}\(net)\u{201D} \u{2014} check your iPhone"
        notFoundCount += 1
        promptIfLost(offlineFor: offlineFor)
    }

    private func look(for net: String, since: Date) async {
        defer { looking = false; lastLook = Date() }
        let visible = await Task.detached { HotspotRadio.isVisible(net) }.value
        // The scan takes seconds: macOS may have connected meanwhile.
        guard enabled, !isOnline, !onHotspot, offlineSince == since else { return }
        let offlineFor = Date().timeIntervalSince(since)
        guard visible else { return notInRange(net, offlineFor: offlineFor) }
        notFoundCount = 0
        if offlineFor < Self.macOSTime {
            note("\u{201C}\(net)\u{201D} in range, macOS is joining")
            statusNote = "Found \u{201C}\(net)\u{201D} \u{2014} macOS is joining\u{2026}"
        } else {
            note("\u{201C}\(net)\u{201D} in range, but macOS hasn't joined yet")
            statusNote = "Choose \u{201C}\(net)\u{201D} from the Wi-Fi menu"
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

extension HotspotFallbackManager {
    // Speak once per outage, and only when it is clearly not a blip.
    private func promptIfLost(offlineFor seconds: TimeInterval) {
        guard notFoundCount >= 3, seconds >= 45,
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
