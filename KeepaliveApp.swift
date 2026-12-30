import SwiftUI
import AppKit
import ServiceManagement

@main
struct KeepaliveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject private var keepAwake = KeepAwakeManager.instance

    var body: some Scene {
        MenuBarExtra {
            DropdownView()
        } label: {
            Image(nsImage: StatusIcon.image(active: keepAwake.active))
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // NSApp.delegate is not reliably this instance under SwiftUI's adaptor,
    // so expose a direct reference for menu buttons.
    static var shared: AppDelegate?
    private var onboardingWindow: NSWindow?
    private var pairingWindow: NSWindow?
    private var hotspotWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        KLog.log("app: launched v\(v)")
        AppDelegate.shared = self
        _ = OfflineAlertManager.instance
        _ = HotspotFallbackManager.instance
        _ = HeartbeatManager.instance
        _ = Updater.instance
        if !UserDefaults.standard.bool(forKey: "onboarded") {
            Task { @MainActor in self.showOnboarding() }
        } else {
            Task { @MainActor in await self.offerHotspotSetup() }
        }
    }

    // Up to 0.18 nothing was asked, and automatic joins never worked: show the
    // setup once to whoever already uses Hotspot Fallback.
    @MainActor
    private func offerHotspotSetup() async {
        let hotspot = HotspotFallbackManager.instance
        guard hotspot.enabled, let first = hotspot.ssids.first else { return }
        await hotspot.checkPermission()
        guard !hotspot.isReady(first), !UserDefaults.standard.bool(forKey: "hotspotSetupOffered") else { return }
        UserDefaults.standard.set(true, forKey: "hotspotSetupOffered")
        showHotspotSetup(first)
    }

    @MainActor
    func showHotspotSetup(_ ssid: String) {
        hotspotWindow?.close()
        let hosting = NSHostingController(rootView: HotspotSetupView(ssid: ssid, onDone: { [weak self] in
            self?.hotspotWindow?.close()
            self?.hotspotWindow = nil
        }))
        let w = NSWindow(contentViewController: hosting)
        w.title = "Hotspot"
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.center()
        w.isReleasedWhenClosed = false
        hotspotWindow = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        HeartbeatManager.instance.goodbye()
        KeepAwakeManager.instance.revertOnQuit()
    }

    @MainActor
    func showPairing() {
        if let w = pairingWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: PairingView(url: HeartbeatManager.instance.pairingURL))
        let w = NSWindow(contentViewController: hosting)
        w.title = "Pair iPhone"
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.center()
        w.isReleasedWhenClosed = false
        pairingWindow = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    func showOnboarding() {
        if let w = onboardingWindow {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = OnboardingView(onDone: { [weak self] in
            UserDefaults.standard.set(true, forKey: "onboarded")
            self?.onboardingWindow?.close()
            self?.onboardingWindow = nil
        })
        let hosting = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: hosting)
        w.title = "Welcome to Keepalive"
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.setContentSize(NSSize(width: 520, height: 560))
        w.center()
        w.isReleasedWhenClosed = false
        onboardingWindow = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - Launch at Login

@MainActor
final class LoginItem: ObservableObject {
    static let instance = LoginItem()
    @Published var enabled: Bool

    private init() {
        enabled = SMAppService.mainApp.status == .enabled
    }

    func setEnabled(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            enabled = SMAppService.mainApp.status == .enabled
        } catch {
            enabled = SMAppService.mainApp.status == .enabled
        }
    }
}

// MARK: - Dropdown

struct DropdownView: View {
    @ObservedObject var stayAwake = StayAwakeManager.instance
    @ObservedObject var keepAwake = KeepAwakeManager.instance
    @ObservedObject var offline = OfflineAlertManager.instance
    @ObservedObject var hotspot = HotspotFallbackManager.instance
    @ObservedObject var login = LoginItem.instance
    @ObservedObject var updater = Updater.instance
    @ObservedObject var heartbeat = HeartbeatManager.instance
    @State private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Keepalive").font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("", selection: $tab) {
                    Text("Controls").tag(0)
                    Text("Settings").tag(1)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)

            divider

            if tab == 0 { controls } else { settings }
        }
        .frame(width: 300)
    }

    // MARK: Controls tab — just the switches, nothing else.
    @ViewBuilder private var controls: some View {
        MenuRow(title: "Stay Awake",
                caption: "No sleep while the lid is open",
                isOn: Binding(get: { stayAwake.active },
                              set: { stayAwake.setActive($0) }))

        MenuRow(title: "Keep Awake \u{00B7} Lid Closed",
                caption: keepAwake.statusNote ?? "Mac won't sleep until you turn this off",
                isOn: Binding(get: { keepAwake.active },
                              set: { keepAwake.setActive($0) }),
                disabled: keepAwake.busy)

        divider

        MenuRow(title: "Offline Alert",
                caption: offline.statusNote ?? "A voice warns you when you drop offline",
                isOn: Binding(get: { offline.enabled },
                              set: { offline.setEnabled($0) }))

        MenuRow(title: "Low Battery Alert",
                caption: "Speaks up below 20% on battery",
                isOn: Binding(get: { offline.batteryEnabled },
                              set: { offline.setBatteryEnabled($0) }))

        MenuRow(title: "Hotspot Fallback",
                caption: hotspot.statusNote ?? (hotspot.ssids.isEmpty
                    ? "Add your phone's hotspot in Settings"
                    : !hotspot.isReady(hotspot.ssids[0]) ? "Not finished: press Set up\u{2026} in Settings"
                    : "Auto-joins \u{201C}\(hotspot.ssids.first ?? "")\u{201D}\(hotspot.ssids.count > 1 ? " +\(hotspot.ssids.count - 1)" : "") when offline"),
                isOn: Binding(get: { hotspot.enabled },
                              set: { hotspot.setEnabled($0) }),
                disabled: hotspot.ssids.isEmpty)

        if updater.updateReady != nil {
            divider
            HStack {
                Text("Update ready").font(.system(size: 11.5)).foregroundStyle(.secondary)
                Spacer()
                Button("Restart to update") { updater.relaunch() }
                    .buttonStyle(.bordered).controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
        }

        divider

        HStack {
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.plain).font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
            Text("v\(updater.currentVersion)")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    // MARK: Settings tab
    @ViewBuilder private var settings: some View {
        sectionHeader("VOICE ALERTS")
        HStack {
            Text("Language").font(.system(size: 12.5))
            Spacer()
            Picker("", selection: Binding(get: { offline.language },
                                          set: { offline.language = $0 })) {
                Text("English").tag("en")
                Text("Italiano").tag("it")
            }
            .pickerStyle(.menu).labelsHidden().fixedSize()
        }
        .padding(.horizontal, 14).padding(.vertical, 4)
        Text("Option-click an alert toggle to preview the voice.")
            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
            .padding(.horizontal, 14).padding(.bottom, 6)

        divider

        sectionHeader("FALLBACK HOTSPOTS \u{00B7} TRIED IN ORDER")
        if hotspot.ssids.isEmpty {
            Text("No hotspot yet \u{2014} add one below.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 2)
        }
        ForEach(Array(hotspot.ssids.enumerated()), id: \.element) { i, s in
            HStack(spacing: 8) {
                Text("\(i + 1).").font(.system(size: 11)).foregroundStyle(.tertiary)
                Text(s).font(.system(size: 12.5)).lineLimit(1)
                Spacer()
                if hotspot.isReady(s) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11)).foregroundStyle(.green)
                        .help("Keepalive can join it by itself")
                }
                Button(hotspot.isReady(s) ? "Password\u{2026}" : "Set up\u{2026}") {
                    AppDelegate.shared?.showHotspotSetup(s)
                }
                .controlSize(.small)
                Button { hotspot.removeSSID(s) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14).padding(.vertical, 3)
        }
        HStack(spacing: 8) {
            Menu("Add saved network") {
                ForEach(HotspotFallbackManager.preferredNetworks().filter { !hotspot.ssids.contains($0) }, id: \.self) { n in
                    Button(n) { hotspot.addSSID(n) }
                }
            }
            .controlSize(.small)
            .fixedSize()
            Spacer()
        }
        .padding(.horizontal, 14).padding(.top, 4)
        Text("Phone not listed? Join its hotspot once from the Wi-Fi menu and it appears here.")
            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 8)

        divider

        sectionHeader("IPHONE ALERTS")
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Notify my iPhone").font(.system(size: 12.5))
                Text("Push when Mac is offline and needs your hotspot")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            Spacer()
            NativeSwitch(isOn: Binding(get: { heartbeat.enabled },
                                       set: {
                                           heartbeat.enabled = $0
                                           if $0 && !heartbeat.isPaired {
                                               AppDelegate.shared?.showPairing()
                                           }
                                       }))
        }
        .padding(.horizontal, 14).padding(.vertical, 4)
        HStack(spacing: 10) {
            if heartbeat.isPaired {
                Label("iPhone paired", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11)).foregroundStyle(.green)
                Button("Show pairing code\u{2026}") { AppDelegate.shared?.showPairing() }
                    .controlSize(.small)
            } else {
                Button("Pair iPhone\u{2026}") { AppDelegate.shared?.showPairing() }
                    .controlSize(.small)
            }
            Spacer()
        }
        .padding(.horizontal, 14).padding(.bottom, 6)

        divider

        sectionHeader("GENERAL")
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { login.enabled },
                                 set: { login.setEnabled($0) })) {
                Text("Start at login").font(.system(size: 12))
            }
            .toggleStyle(.checkbox)
            Spacer()
            Button("Welcome Tour") { AppDelegate.shared?.showOnboarding() }
                .buttonStyle(.plain)
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)

        UpdateRow()
    }

    private func sectionHeader(_ t: String) -> some View {
        Text(t)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 4)
    }

    private var divider: some View {
        Divider().padding(.horizontal, 10)
    }
}


struct MenuRow: View {
    let title: String
    let caption: String
    @Binding var isOn: Bool
    var disabled: Bool = false

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                Text(caption)
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            NativeSwitch(isOn: $isOn, disabled: disabled)
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
    }
}

// NSSwitch wrapper: SwiftUI's Toggle desaturates in a non-key MenuBarExtra
// window; NSSwitch drawn directly keeps its tint.
struct NativeSwitch: NSViewRepresentable {
    @Binding var isOn: Bool
    var disabled: Bool = false

    func makeNSView(context: Context) -> NSSwitch {
        let s = NSSwitch()
        s.controlSize = .small
        s.target = context.coordinator
        s.action = #selector(Coordinator.changed(_:))
        return s
    }

    func updateNSView(_ s: NSSwitch, context: Context) {
        s.state = isOn ? .on : .off
        s.isEnabled = !disabled
        context.coordinator.binding = $isOn
    }

    func makeCoordinator() -> Coordinator { Coordinator(binding: $isOn) }

    final class Coordinator: NSObject {
        var binding: Binding<Bool>
        init(binding: Binding<Bool>) { self.binding = binding }
        @objc func changed(_ sender: NSSwitch) {
            binding.wrappedValue = sender.state == .on
        }
    }
}

// MARK: - Onboarding

struct OnboardingView: View {
    let onDone: () -> Void
    @State private var page = 0
    @State private var networks: [String] = []
    @State private var selectedSSID: String = UserDefaults.standard.string(forKey: "hotspotSSID") ?? ""
    @State private var startAtLogin = true
    @ObservedObject private var hotspot = HotspotFallbackManager.instance
    @ObservedObject private var keepAwake = KeepAwakeManager.instance
    @ObservedObject private var alerts = OfflineAlertManager.instance
    @ObservedObject private var heartbeat = HeartbeatManager.instance

    private let pages = 6

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            Group {
                switch page {
                case 0: welcome
                case 1: keepAwakePage
                case 2: alertsPage
                case 3: hotspotPage
                case 4: pairingPage
                default: finishPage
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 44)
            Spacer()
            HStack(spacing: 6) {
                ForEach(0..<pages, id: \.self) { i in
                    Circle().fill(i == page ? Color.primary : Color.secondary.opacity(0.3))
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.bottom, 14)
            HStack(spacing: 14) {
                if page > 0 {
                    Button("Back") { page -= 1 }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Spacer()
                if (1...4).contains(page), !stepDone {
                    Button("Skip") { page += 1 }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Button(primaryTitle) { primaryAction() }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
            .padding(.horizontal, 28).padding(.bottom, 24)
        }
        .frame(width: 520, height: 560)
        .onAppear { networks = HotspotFallbackManager.preferredNetworks() }
        .onChange(of: page) { p in
            if p == 4 { heartbeat.ensureRegistered() }
        }
    }

    // Whether the current step's feature is already on (primary becomes Continue).
    private var stepDone: Bool {
        switch page {
        case 1: return keepAwake.active
        case 2: return alerts.enabled
        case 3: return selectedSSID.isEmpty ? !hotspot.ssids.isEmpty : false
        case 4: return heartbeat.enabled
        default: return true
        }
    }

    private var primaryTitle: String {
        if page == pages - 1 { return "Done" }
        if stepDone { return "Continue" }
        switch page {
        case 1: return "Enable Keep Awake"
        case 2: return "Enable Voice Alerts"
        case 3: return selectedSSID.isEmpty ? "Continue" : "Enable Hotspot Fallback"
        case 4: return "Enable iPhone Alerts"
        default: return "Continue"
        }
    }

    private func primaryAction() {
        switch page {
        case 1:
            if !keepAwake.active { keepAwake.setActive(true) }
        case 2:
            if !alerts.enabled {
                alerts.setEnabled(true)
                alerts.setBatteryEnabled(true)
            }
        case 3:
            applyHotspot()
        case 4:
            if !heartbeat.enabled { heartbeat.enabled = true }
        default:
            break
        }
        if page == pages - 1 {
            if startAtLogin { LoginItem.instance.setEnabled(true) }
            onDone()
        } else {
            page += 1
        }
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Image(nsImage: StatusIcon.image(active: false))
                .resizable().scaledToFit().frame(width: 72, height: 60)
            Text("Keepalive").font(.system(size: 30, weight: .bold))
            Text("Your MacBook, always online.\nThe next steps switch everything on — skip what you don't need, change anything later from the menu bar.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .font(.system(size: 14))
        }
    }

    private var keepAwakePage: some View {
        VStack(spacing: 14) {
            Image(systemName: "laptopcomputer").font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
            Text("Keep Awake").font(.system(size: 24, weight: .bold))
            Text("Close the lid, keep working. Your Mac stays on for downloads, servers and AI agents — until you turn it off. The only exception: it shuts off if the Mac overheats.\n\nEnabling asks for your Mac password — only this once.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)
            if keepAwake.active {
                Label("Enabled", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(.green)
            }
        }
    }

    private var alertsPage: some View {
        VStack(spacing: 14) {
            Image(systemName: "speaker.wave.2.fill").font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
            Text("Offline & Battery Alerts").font(.system(size: 24, weight: .bold))
            Text("A voice tells you out loud when your Mac drops offline and when it's back, and warns you below 20% battery. No missed notifications — you hear it across the room.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)
            Picker("Voice language", selection: Binding(
                get: { alerts.language },
                set: { alerts.language = $0 }
            )) {
                Text("English").tag("en")
                Text("Italiano").tag("it")
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 240)
            if alerts.enabled {
                Label("Enabled", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(.green)
            }
        }
    }

    private var hotspotPage: some View {
        VStack(spacing: 12) {
            Image(systemName: "personalhotspot").font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
            Text("Hotspot Fallback").font(.system(size: 24, weight: .bold))
            Text("When your Wi-Fi dies, Keepalive automatically joins your phone's hotspot. Pick it from your saved networks below: Keepalive then asks for its password and one macOS permission, only once.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary).font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            if networks.isEmpty {
                Text("No saved Wi-Fi networks found.")
                    .font(.system(size: 12)).foregroundStyle(.tertiary)
            } else {
                Picker("Hotspot", selection: $selectedSSID) {
                    Text("None — skip for now").tag("")
                    ForEach(networks, id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 300)
            }
            if !hotspot.ssids.isEmpty {
                Label("\(hotspot.ssids[0]) configured", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(.green)
            }
            Text("Phone not listed? Join its hotspot once from the Wi-Fi menu, then come back — it will appear here. You can add more hotspots later in Settings.")
                .multilineTextAlignment(.center)
                .font(.system(size: 11)).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var pairingPage: some View {
        VStack(spacing: 10) {
            Text("iPhone Alerts").font(.system(size: 24, weight: .bold))
            Text("If the Mac stays offline, your iPhone gets a notification so you can turn on its hotspot. Scan the QR with the iPhone camera, add the web app to the Home Screen, open it and enable notifications.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary).font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
            if let qr = PairingView.qrImage(for: heartbeat.pairingURL.absoluteString) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable().frame(width: 150, height: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            VStack(spacing: 2) {
                Text("Pairing code").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                Text(heartbeat.deviceId.prefix(6).uppercased())
                    .font(.system(size: 22, weight: .bold, design: .monospaced))
                    .kerning(2)
                    .fixedSize()
            }
            if heartbeat.isPaired {
                Label("iPhone paired", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(.green)
            }
        }
    }

    private var finishPage: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 44, weight: .light))
                .foregroundStyle(.green)
            Text("You're set").font(.system(size: 24, weight: .bold))
            Text("Keepalive lives in your menu bar — look for the pulse icon.\nEverything you enabled is already running; the rest is one switch away.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary).font(.system(size: 14))
            Toggle("Start Keepalive at login", isOn: $startAtLogin)
                .toggleStyle(.checkbox)
                .padding(.top, 6)
        }
    }

    private func applyHotspot() {
        if !selectedSSID.isEmpty {
            hotspot.addSSID(selectedSSID)
            hotspot.setEnabled(true)
            UserDefaults.standard.set(true, forKey: "hotspotSetupOffered")
            if !hotspot.isReady(selectedSSID) { AppDelegate.shared?.showHotspotSetup(selectedSSID) }
        }
    }
}
