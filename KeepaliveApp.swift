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
        }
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
        Text("Phone not listed? Join its hotspot once from the Wi-Fi menu \u{2014} macOS saves the password and it appears here.")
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

    private let pages = 5

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 28)
            Group {
                switch page {
                case 0: welcome
                case 1: featureCard(icon: "lid.and.cursor" , sf: "laptopcomputer",
                                    title: "Keep Awake",
                                    text: "Close the lid, keep working. Your Mac stays on for downloads, servers and AI agents — until you turn it off. The only exception: it shuts off if the Mac overheats. Asks for your Mac password only the first time.")
                case 2: featureCard(icon: "speaker", sf: "speaker.wave.2.fill",
                                    title: "Offline & Battery Alerts",
                                    text: "A voice tells you out loud when your Mac drops offline (3 reminders, 5 minutes apart) and when it's back. A separate alert warns you below 20% battery. No missed notifications — you hear it across the room.")
                case 3: hotspotPage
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
            HStack {
                if page > 0 {
                    Button("Back") { page -= 1 }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Spacer()
                Button(page == pages - 1 ? "Done" : "Continue") {
                    if page == 3 { applyHotspot() }
                    if page == pages - 1 {
                        if startAtLogin { LoginItem.instance.setEnabled(true) }
                        onDone()
                    } else { page += 1 }
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
            }
            .padding(.horizontal, 28).padding(.bottom, 24)
        }
        .frame(width: 520, height: 560)
        .onAppear { networks = HotspotFallbackManager.preferredNetworks() }
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Image(nsImage: StatusIcon.image(active: false))
                .resizable().scaledToFit().frame(width: 72, height: 60)
            Text("Keepalive").font(.system(size: 30, weight: .bold))
            Text("Your MacBook, always online.\nFour small switches that keep you connected, awake and warned — from the menu bar.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .font(.system(size: 14))
        }
    }

    private func featureCard(icon: String, sf: String, title: String, text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: sf).font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
            Text(title).font(.system(size: 24, weight: .bold))
            Text(text)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hotspotPage: some View {
        VStack(spacing: 12) {
            Image(systemName: "personalhotspot").font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
            Text("Hotspot Fallback").font(.system(size: 24, weight: .bold))
            Text("When your Wi-Fi dies, Keepalive automatically joins your phone's hotspot. Pick it from your saved networks below — the password is already in your keychain, nothing to type.")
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
            Text("Phone not listed? Join its hotspot once from the Wi-Fi menu, then come back — it will appear here. You can add more hotspots later in Settings.")
                .multilineTextAlignment(.center)
                .font(.system(size: 11)).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var finishPage: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 44, weight: .light))
                .foregroundStyle(.green)
            Text("You're set").font(.system(size: 24, weight: .bold))
            Text("Keepalive lives in your menu bar — look for the pulse icon.\nFlip the switches you need; everything stays off until you turn it on.")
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
        }
    }
}
