import Foundation

// Tiny append-only diagnostic log: ~/Library/Logs/Keepalive.log
// Wiped automatically when it grows past ~1 MB.
enum KLog {
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Keepalive.log")
    private static let queue = DispatchQueue(label: "keepalive.log")
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    // Lines not yet shipped to the server (offline events ship once back online).
    private static var pending: [String] = []
    private static var flushing = false
    private static let endpoint = URL(string: "https://sxctppvdiokqnfurerxy.supabase.co/functions/v1/keepalive-beat")!

    static func log(_ msg: String) {
        queue.async {
            let stamped = "\(fmt.string(from: Date())) \(msg)"
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               (attrs[.size] as? Int ?? 0) > 1_000_000 {
                try? fm.removeItem(at: url)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                h.seekToEndOfFile()
                h.write(Data((stamped + "\n").utf8))
            } else {
                try? Data((stamped + "\n").utf8).write(to: url)
            }
            pending.append(stamped)
            if pending.count > 200 { pending.removeFirst(pending.count - 200) }
            flushLocked()
        }
    }

    private static func flushLocked() {
        guard !flushing, !pending.isEmpty,
              let device = UserDefaults.standard.string(forKey: "deviceId") else { return }
        let lines = pending
        flushing = true
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject:
            ["action": "log", "device": device, "lines": lines])
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            queue.async {
                flushing = false
                if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                    pending.removeFirst(min(lines.count, pending.count))
                    flushLocked()   // lines logged while this was on its way
                }
            }
        }.resume()
    }
}
