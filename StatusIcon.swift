import AppKit

// Menu bar icon: a heartbeat/pulse line (template image, adapts to menu bar
// theme). A small dot appears when Keep Awake (lid closed) is armed.
enum StatusIcon {
    static func image(active: Bool) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath()
            path.lineWidth = 1.8
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            // pulse: flat — spike up — spike down — flat
            let midY: CGFloat = 9
            path.move(to: NSPoint(x: 1, y: midY))
            path.line(to: NSPoint(x: 6.5, y: midY))
            path.line(to: NSPoint(x: 9.5, y: 15))
            path.line(to: NSPoint(x: 13, y: 3.5))
            path.line(to: NSPoint(x: 15.5, y: midY))
            path.line(to: NSPoint(x: 21, y: midY))
            NSColor.black.setStroke()
            path.stroke()
            if active {
                let dot = NSBezierPath(ovalIn: NSRect(x: 17.5, y: 13.0, width: 4, height: 4))
                NSColor.black.setFill()
                dot.fill()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}
