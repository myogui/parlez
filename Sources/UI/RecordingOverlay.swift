import AppKit

/// A small floating capsule: red dot, elapsed time, two level meters (you / them), stop button.
final class RecordingOverlay {
    private var panel: NSPanel?
    private var timer: Timer?
    private let timeLabel = NSTextField(labelWithString: "00:00")
    private let youMeter = MeterView()
    private let themMeter = MeterView()
    private let status = NSTextField(labelWithString: "")
    var onStop: (() -> Void)?
    var levels: (() -> (Float, Float))?
    var elapsed: (() -> Double)?

    func show() {
        guard panel == nil else { return }
        let w: CGFloat = 300, h: CGFloat = 40
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                        styleMask: [.nonactivatingPanel, .borderless, .hudWindow], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isOpaque = false; p.backgroundColor = .clear
        p.isMovableByWindowBackground = true
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        effect.material = .hudWindow; effect.state = .active
        effect.wantsLayer = true; effect.layer?.cornerRadius = h / 2; effect.layer?.masksToBounds = true
        p.contentView = effect

        let dot = NSView(frame: NSRect(x: 14, y: 15, width: 10, height: 10))
        dot.wantsLayer = true; dot.layer?.backgroundColor = NSColor.systemRed.cgColor; dot.layer?.cornerRadius = 5
        let blink = CABasicAnimation(keyPath: "opacity"); blink.fromValue = 1; blink.toValue = 0.25
        blink.duration = 0.8; blink.autoreverses = true; blink.repeatCount = .infinity
        dot.layer?.add(blink, forKey: "blink")

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timeLabel.frame = NSRect(x: 32, y: 11, width: 60, height: 18)

        let you = NSTextField(labelWithString: "You"); you.font = .systemFont(ofSize: 9); you.textColor = .secondaryLabelColor
        you.frame = NSRect(x: 96, y: 22, width: 30, height: 12)
        youMeter.frame = NSRect(x: 126, y: 25, width: 100, height: 6)
        let them = NSTextField(labelWithString: "Them"); them.font = .systemFont(ofSize: 9); them.textColor = .secondaryLabelColor
        them.frame = NSRect(x: 96, y: 7, width: 30, height: 12)
        themMeter.frame = NSRect(x: 126, y: 10, width: 100, height: 6)

        let stop = NSButton(title: "Stop", target: self, action: #selector(stopPressed))
        stop.bezelStyle = .inline
        stop.font = .systemFont(ofSize: 11, weight: .medium)
        stop.frame = NSRect(x: 238, y: 8, width: 52, height: 24)

        [dot, timeLabel, you, youMeter, them, themMeter, stop].forEach(effect.addSubview)
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.midX - w / 2, y: f.maxY - h - 8))
        }
        p.orderFrontRegardless()
        panel = p
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tickUI() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func hide() {
        timer?.invalidate(); timer = nil
        panel?.orderOut(nil); panel = nil
    }

    @objc private func stopPressed() { onStop?() }

    private func tickUI() {
        timeLabel.stringValue = formatClock(elapsed?() ?? 0)
        let (a, b) = levels?() ?? (0, 0)
        youMeter.level = a; themMeter.level = b
    }
}

final class MeterView: NSView {
    var level: Float = 0 { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor.white.withAlphaComponent(0.15).setFill(); track.fill()
        // Perceptual-ish scale so quiet speech still shows.
        let v = CGFloat(min(1, max(0, pow(Double(level), 0.5))))
        guard v > 0.01 else { return }
        var r = bounds; r.size.width = bounds.width * v
        let fill = NSBezierPath(roundedRect: r, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        (v > 0.9 ? NSColor.systemRed : NSColor.systemGreen).setFill(); fill.fill()
    }
}
