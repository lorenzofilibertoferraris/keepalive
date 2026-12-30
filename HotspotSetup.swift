import SwiftUI
import AppKit

// One small window for the two things a join needs: the hotspot's password and
// macOS's permission. Not a modal alert: that would stop the heartbeat timer,
// and the iPhone would be told this Mac is offline.
struct HotspotSetupView: View {
    let ssid: String
    let onDone: () -> Void
    @ObservedObject private var hotspot = HotspotFallbackManager.instance
    @State private var password = ""
    @State private var problem: String? = nil
    @State private var busy = false

    private var saved: Bool { hotspot.withPassword.contains(ssid) }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "personalhotspot").font(.system(size: 34, weight: .light))
                .foregroundStyle(.tint)
            Text("Join \u{201C}\(ssid)\u{201D} automatically")
                .font(.system(size: 18, weight: .bold)).multilineTextAlignment(.center)
            Text("When your Wi-Fi drops, Keepalive can join this hotspot by itself. It needs two things, only once.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                step(done: saved, "Hotspot password",
                     "On the iPhone: Settings \u{203A} Personal Hotspot. It stays in this Mac\u{2019}s keychain.")
                SecureField(saved ? "Saved. Type to replace it" : "Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .padding(.leading, 26)
                    .onSubmit(go)
                step(done: hotspot.allowed, "Location permission",
                     "macOS hides Wi-Fi names without it. Keepalive never reads your location.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let problem {
                Text(problem).font(.system(size: 11.5)).foregroundStyle(.orange)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Not now", action: onDone).buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(hotspot.isReady(ssid) && password.isEmpty ? "Done" : "Continue", action: go)
                    .keyboardShortcut(.defaultAction).controlSize(.large).disabled(busy)
            }
        }
        .padding(28).frame(width: 400)
        .task { await hotspot.checkPermission() }
    }

    private func step(done: Bool, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.green : Color.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func go() {
        guard !busy else { return }
        problem = nil
        if password.isEmpty, !saved { problem = "Type the hotspot password first."; return }
        if !password.isEmpty, !HotspotPasswords.isValid(password) {
            problem = "Hotspot passwords have 8 to 63 characters."; return
        }
        busy = true
        Task {
            defer { busy = false }
            if !password.isEmpty {
                guard await hotspot.savePassword(password, for: ssid) else {
                    problem = "The keychain refused the password. Please try again."; return
                }
                password = ""
            }
            if !hotspot.allowed {
                let answer = await hotspot.askPermission()
                guard answer == "allowed" else {
                    problem = answer == "no answer" || answer.hasPrefix("error")
                        ? "macOS blocked \u{201C}Keepalive Hotspot\u{201D}, a part of this app. Allow it in System Settings \u{203A} Privacy & Security \u{203A} Open Anyway, then press Continue."
                        : "macOS didn\u{2019}t allow it. Turn on \u{201C}Keepalive Hotspot\u{201D} in System Settings \u{203A} Privacy & Security \u{203A} Location Services, then press Continue."
                    return
                }
            }
            onDone()
        }
    }
}
