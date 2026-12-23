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

    static func log(_ msg: String) {
        queue.async {
            let line = "\(fmt.string(from: Date())) \(msg)\n"
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               (attrs[.size] as? Int ?? 0) > 1_000_000 {
                try? fm.removeItem(at: url)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
