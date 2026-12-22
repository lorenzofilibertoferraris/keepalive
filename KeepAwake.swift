import Foundation
import AppKit
import Combine

// "Keep Awake · Lid Closed" — keeps the Mac running with the lid shut via
// `pmset disablesleep 1` (admin prompt). Stays ON until the user turns it
// off; the only auto-disable is thermal emergency (state CRITICAL; serious
// shows a warning). Reverts on quit and recovers dirty state at launch so
// a crash never leaves a Mac sleepless in a bag.
@MainActor
final class KeepAwakeManager: ObservableObject {
    static let instance = KeepAwakeManager()

    @Published var active = false
    @Published var busy = false
    @Published var statusNote: String? = nil

    private var watchdog: Timer? = nil
    private var thermalObserver: NSObjectProtocol? = nil

    private init() {
        if UserDefaults.standard.bool(forKey: "keepAwakeActive") || Self.systemSleepDisabled() {
            NSLog("keepalive: dirty keep-awake state — restoring normal sleep")
            Task { _ = await Self.runPmset(disable: false) }
            UserDefaults.standard.set(false, forKey: "keepAwakeActive")
        }
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.thermalChanged() }
        }
    }

    func setActive(_ on: Bool) {
        if on { enable() } else { disable(reason: nil) }
    }

    private func enable() {
        guard !busy, !active else { return }
        busy = true
        statusNote = nil
        Task { @MainActor in
            if await Self.runPmset(disable: true) {
                active = true
                UserDefaults.standard.set(true, forKey: "keepAwakeActive")
                startWatchdog()
                HeartbeatManager.instance.beat()
            } else {
                statusNote = "Not enabled (admin authorization needed)"
            }
            busy = false
        }
    }

    func disable(reason: String?) {
        guard active, !busy else { return }
        busy = true
        Task { @MainActor in
            _ = await Self.runPmset(disable: false)
            active = false
            UserDefaults.standard.set(false, forKey: "keepAwakeActive")
            stopWatchdog()
            HeartbeatManager.instance.beat()
            statusNote = reason
            busy = false
        }
    }

    nonisolated func revertOnQuit() {
        if UserDefaults.standard.bool(forKey: "keepAwakeActive") {
            _ = Self.runPmsetSync(disable: false)
            UserDefaults.standard.set(false, forKey: "keepAwakeActive")
        }
    }

    private func startWatchdog() {
        watchdog = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
        watchdog?.tolerance = 5
    }

    private func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
    }

    private func check() {
        guard active else { return }
        if ProcessInfo.processInfo.thermalState == .critical {
            disable(reason: "Turned off — Mac too hot")
        }
    }

    private func thermalChanged() {
        guard active else { return }
        switch ProcessInfo.processInfo.thermalState {
        case .critical:
            disable(reason: "Turned off — Mac too hot")
        case .serious:
            statusNote = "Mac is getting warm — will turn off if it worsens"
        default:
            if statusNote?.contains("warm") == true { statusNote = nil }
        }
    }

    private static func runPmset(disable: Bool) async -> Bool {
        await Task.detached { runPmsetSync(disable: disable) }.value
    }

    // First try passwordless sudo (works once our narrow sudoers rule is in
    // place). Otherwise one admin prompt that BOTH runs pmset and installs
    // /etc/sudoers.d/keepalive allowing only `pmset disablesleep 1|0`
    // without a password — so the password is asked at most once, ever.
    private nonisolated static func runPmsetSync(disable: Bool) -> Bool {
        let arg = disable ? "1" : "0"
        if runQuiet("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "disablesleep", arg]) {
            return true
        }
        let rule = "%admin ALL=(root) NOPASSWD: /usr/bin/pmset disablesleep 1, /usr/bin/pmset disablesleep 0"
        let shell = "/usr/bin/pmset disablesleep \(arg); echo '\(rule)' > /etc/sudoers.d/keepalive; /bin/chmod 440 /etc/sudoers.d/keepalive"
        let prompt = disable
            ? "Keepalive will keep your Mac awake with the lid closed (asked only this once)."
            : "Keepalive is restoring normal sleep (asked only this once)."
        let script = "do shell script \"\(shell.replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges with prompt \"\(prompt)\""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        p.standardError = Pipe()
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private nonisolated static func runQuiet(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private nonisolated static func systemSleepDisabled() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g"]
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        guard let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) else { return false }
        return out.range(of: #"SleepDisabled\s+1"#, options: .regularExpression) != nil
    }
}
