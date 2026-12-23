import Foundation
import AppKit
import Combine
import SwiftUI

private enum UpdaterConfig {
    static let repo = "lorenzofilibertoferraris/keepalive"
    static let assetName = "Keepalive.zip"
}

// Self-update via GitHub Releases (public repo, no token): check at launch
// (+30 s), every hour and on demand; stage copy-then-swap; relaunch unless Keep Awake
// is active (quitting would revert pmset).
@MainActor
final class Updater: ObservableObject {
    static let instance = Updater()

    enum Status: Equatable { case idle, checking, upToDate, failed }
    private enum Outcome { case upToDate, failed, staged(String) }

    @Published var updateReady: String? = nil
    @Published private(set) var status: Status = .idle
    private var busy = false
    private var timer: Timer? = nil

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private init() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            await self.check()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
        timer?.tolerance = 300
    }

    func check() async {
        guard !busy, updateReady == nil else { return }
        busy = true
        status = .checking
        defer { busy = false }
        let current = currentVersion
        let bundlePath = Bundle.main.bundlePath
        let outcome = await Task.detached {
            await Self.fetchAndStage(current: current, bundlePath: bundlePath)
        }.value
        switch outcome {
        case .upToDate: status = .upToDate; return
        case .failed: status = .failed; return
        case .staged(let version): status = .idle; updateReady = version
        }
        if !KeepAwakeManager.instance.active {
            relaunch()
        }
    }

    func relaunch() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"\(path)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    private nonisolated static func fetchAndStage(current: String, bundlePath: String) async -> Outcome {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(UpdaterConfig.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]]
        else { return .failed }
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard isNewer(latest, than: current) else { return .upToDate }
        guard let asset = assets.first(where: { ($0["name"] as? String) == UpdaterConfig.assetName }),
              let urlString = asset["browser_download_url"] as? String,
              let url = URL(string: urlString)
        else { return .failed }
        guard let (zipTmp, _) = try? await URLSession.shared.download(from: url) else { return .failed }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("keepalive-update-\(latest)")
        try? fm.removeItem(at: work)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        guard shell("/usr/bin/ditto", ["-xk", zipTmp.path, work.path]) else { return .failed }
        let newApp = work.appendingPathComponent("Keepalive.app")
        guard fm.fileExists(atPath: newApp.appendingPathComponent("Contents/MacOS/Keepalive").path)
        else { return .failed }
        let dest = URL(fileURLWithPath: bundlePath)
        let stagedCopy = dest.deletingLastPathComponent().appendingPathComponent("Keepalive.app.new")
        try? fm.removeItem(at: stagedCopy)
        guard shell("/usr/bin/ditto", [newApp.path, stagedCopy.path]) else { return .failed }
        do {
            try fm.removeItem(at: dest)
            try fm.moveItem(at: stagedCopy, to: dest)
        } catch {
            return .failed
        }
        try? fm.removeItem(at: work)
        return .staged(latest)
    }

    private nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let av = a.split(separator: ".").map { Int($0) ?? 0 }
        let bv = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(av.count, bv.count) {
            let x = i < av.count ? av[i] : 0
            let y = i < bv.count ? bv[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private nonisolated static func shell(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardError = Pipe()
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

// Settings row: manual update check with a visible outcome.
struct UpdateRow: View {
    @ObservedObject var updater = Updater.instance

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Version \(updater.currentVersion)").font(.system(size: 12))
                if let note {
                    Text(note).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if updater.updateReady != nil {
                Button("Restart to update") { updater.relaunch() }
                    .buttonStyle(.bordered).controlSize(.small)
            } else {
                Button("Check for updates") { Task { await updater.check() } }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(updater.status == .checking)
            }
        }
        .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 10)
    }

    private var note: String? {
        if let v = updater.updateReady { return "Version \(v) is ready" }
        switch updater.status {
        case .idle: return nil
        case .checking: return "Checking\u{2026}"
        case .upToDate: return "You're up to date"
        case .failed: return "Couldn't update. Try again later."
        }
    }
}
