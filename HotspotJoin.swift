import Foundation
import AppKit
import CoreWLAN

/// Is a network in range? Only scans: the current link stays up.
/// Blocking (seconds), never on the main thread.
enum HotspotRadio {
    static func isVisible(_ ssid: String) -> Bool {
        guard let wifi = CWWiFiClient.shared().interface() else { return false }
        if !wifi.powerOn() { try? wifi.setPower(true) }
        return !((try? wifi.scanForNetworks(withName: ssid)) ?? []).isEmpty
    }
}

/// Talks to the "Keepalive Hotspot" helper app (why it exists: helper/main.swift).
enum HotspotHelper {
    /// allowed | not allowed | denied | joined | already joined | not visible
    /// | no password | error: … | no answer
    @MainActor
    static func run(_ command: [String], timeout: TimeInterval) async -> String {
        let app = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Keepalive Hotspot.app")
        let answer = FileManager.default.temporaryDirectory
            .appendingPathComponent("keepalive-hotspot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: answer) }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = command + [answer.path]
        cfg.createsNewApplicationInstance = true
        cfg.activates = command.first == "ask"
        cfg.addsToRecentItems = false
        do {
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: cfg)
        } catch {
            return "error: helper didn't start: \(error.localizedDescription)"
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let s = try? String(contentsOf: answer, encoding: .utf8) { return s }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return "no answer"
    }
}
