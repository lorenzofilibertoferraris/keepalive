import Foundation
import AppKit
import Combine

private enum UpdaterConfig {
    static let repo = "lorenzofilibertoferraris/keepalive"
    static let assetName = "Keepalive.zip"
}

// Self-update via GitHub Releases (public repo, no token): check at launch
// (+30 s) and every 4 h; stage copy-then-swap; relaunch unless Keep Awake
// is active (quitting would revert pmset).
@MainActor
final class Updater: ObservableObject {
    static let instance = Updater()

    @Published var updateReady: String? = nil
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
        timer = Timer.scheduledTimer(withTimeInterval: 4 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
        timer?.tolerance = 300
    }

    func check() async {
        guard !busy, updateReady == nil else { return }
        busy = true
        defer { busy = false }
        let current = currentVersion
        let bundlePath = Bundle.main.bundlePath
        let staged = await Task.detached {
            await Self.fetchAndStage(current: current, bundlePath: bundlePath)
        }.value
        guard let staged else { return }
        updateReady = staged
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

    private nonisolated static func fetchAndStage(current: String, bundlePath: String) async -> String? {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(UpdaterConfig.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]]
        else { return nil }
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard isNewer(latest, than: current) else { return nil }
        guard let asset = assets.first(where: { ($0["name"] as? String) == UpdaterConfig.assetName }),
              let urlString = asset["browser_download_url"] as? String,
              let url = URL(string: urlString)
        else { return nil }
        guard let (zipTmp, _) = try? await URLSession.shared.download(from: url) else { return nil }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("keepalive-update-\(latest)")
        try? fm.removeItem(at: work)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        guard shell("/usr/bin/ditto", ["-xk", zipTmp.path, work.path]) else { return nil }
        let newApp = work.appendingPathComponent("Keepalive.app")
        guard fm.fileExists(atPath: newApp.appendingPathComponent("Contents/MacOS/Keepalive").path)
        else { return nil }
        let dest = URL(fileURLWithPath: bundlePath)
        let stagedCopy = dest.deletingLastPathComponent().appendingPathComponent("Keepalive.app.new")
        try? fm.removeItem(at: stagedCopy)
        guard shell("/usr/bin/ditto", [newApp.path, stagedCopy.path]) else { return nil }
        do {
            try fm.removeItem(at: dest)
            try fm.moveItem(at: stagedCopy, to: dest)
        } catch {
            return nil
        }
        try? fm.removeItem(at: work)
        return latest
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
