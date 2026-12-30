import Foundation

// Hotspot passwords, in the login keychain. Written and read through Apple's
// `security` tool: Keepalive is ad-hoc signed, so an item owned by the app
// itself would ask for permission again after every update. The password goes
// through stdin, never through the arguments (visible to other processes).
enum HotspotPasswords {
    private static let service = "com.rollingsquare.keepalive.hotspot"
    private static let tool = "/usr/bin/security"

    private static func hex(_ s: String) -> String {
        s.utf8.map { String(format: "%02x", $0) }.joined()
    }
    private static func unhex(_ h: String) -> String? {
        let c = Array(h.utf8)
        guard !c.isEmpty, c.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        for i in stride(from: 0, to: c.count, by: 2) {
            guard let b = UInt8(String(decoding: c[i...i + 1], as: UTF8.self), radix: 16) else { return nil }
            out.append(b)
        }
        return String(bytes: out, encoding: .utf8)
    }

    static func isValid(_ password: String) -> Bool { (8...63).contains(password.utf8.count) }

    // Name and password are stored as hex text: no quoting to get wrong.
    static func save(_ password: String, for ssid: String) -> Bool {
        let line = "add-generic-password -U -a \(hex(ssid)) -s \(service) -l \"Keepalive hotspot\" -T \(tool) -w \(hex(password))\n"
        return run(["-i"], stdin: line) != nil && load(for: ssid) == password
    }
    static func load(for ssid: String) -> String? {
        run(["find-generic-password", "-a", hex(ssid), "-s", service, "-w"])
            .flatMap { unhex($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    static func remove(for ssid: String) {
        _ = run(["delete-generic-password", "-a", hex(ssid), "-s", service])
    }

    private static func run(_ args: [String], stdin: String? = nil) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(), input = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = input
        do { try p.run() } catch { return nil }
        if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
    }
}
