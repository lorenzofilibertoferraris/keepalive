import AppKit
import CoreLocation
import CoreWLAN

// "Keepalive Hotspot" — the only part that joins a hotspot, kept in its own app.
// macOS gives Wi-Fi names only to apps with Location permission, and a join
// without the name fails (-3900) and drops the current link. The permission of
// an ad-hoc signed app is tied to its exact binary, so Keepalive itself would
// lose it at every update. This helper is built once and shipped unchanged:
// rebuilding it makes every user click Allow again. See helper/build.sh.
//
// Arguments: ask | check | join <ssid>, then the file to write the answer to.
let args = CommandLine.arguments
guard args.count >= 3 else { exit(2) }
let mode = args[1]
let answerFile = URL(fileURLWithPath: args[args.count - 1])

func finish(_ answer: String) -> Never {
    try? Data(answer.utf8).write(to: answerFile, options: .atomic)
    exit(0)
}

func join(_ ssid: String) -> String {
    guard let wifi = CWWiFiClient.shared().interface() else { return "error: no Wi-Fi" }
    if !wifi.powerOn() { try? wifi.setPower(true) }
    var network: CWNetwork?
    for _ in 0..<2 where network == nil {
        network = ((try? wifi.scanForNetworks(withName: ssid)) ?? [])
            .filter { $0.ssid == ssid }.max { $0.rssiValue < $1.rssiValue }
    }
    guard let network else { return "not visible" }
    guard let password = HotspotPasswords.load(for: ssid) else { return "no password" }
    // macOS may have got there first: joining again would only drop the link.
    if wifi.ssid() == ssid { return "already joined" }
    do {
        try wifi.associate(to: network, password: password)
        return "joined"
    } catch {
        return "error: \((error as NSError).code) \(error.localizedDescription)"
    }
}

final class Helper: NSObject, NSApplicationDelegate {
    let location = CLLocationManager()
    let started = Date()

    func applicationDidFinishLaunching(_ n: Notification) {
        if mode == "ask" {
            NSApp.activate(ignoringOtherApps: true)
            location.requestWhenInUseAuthorization()
        }
        // Polled: the delegate callback doesn't come when it was already allowed.
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { t in
            switch self.location.authorizationStatus {
            case .authorizedAlways:
                t.invalidate()
                guard mode == "join", args.count >= 4 else { finish("allowed") }
                DispatchQueue.global().async { finish(join(args[2])) }
            case .denied, .restricted:
                finish("denied")
            default:
                if Date().timeIntervalSince(self.started) > (mode == "ask" ? 120 : 5) { finish("not allowed") }
            }
        }
    }
}

let helper = Helper()
NSApplication.shared.delegate = helper
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
