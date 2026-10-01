import AppKit

/// The "call detected, record?" prompt and small toasts, top-right of the main screen.
final class ActionPanel {
    private var panel: NSPanel?
    private var dismissTimer: Timer?
    private var toasts: [NSPanel] = []

    func askToRecord(appName: String, autoDismiss: Double, onRecord: @escaping () -> Void, onDecline: @escaping () -> Void) {
        close()
        let p = makePanel(width: 340, height: 96)
        let v = p.contentView!
        let title = label("Call detected in \(appName)", size: 14, bold: true)
        title.frame = NSRect(x: 16, y: 58, width: 308, height: 20)
        let sub = label("Record both sides and write a note?", size: 12, bold: false)
        sub.textColor = .secondaryLabelColor
        sub.frame = NSRect(x: 16, y: 40, width: 308, height: 16)
        let record = NSButton(title: "Record", target: nil, action: nil)
        record.bezelStyle = .rounded; record.keyEquivalent = "\r"
        record.frame = NSRect(x: 240, y: 8, width: 90, height: 28)
        let no = NSButton(title: "Not now", target: nil, action: nil)
        no.bezelStyle = .rounded; no.keyEquivalent = "\u{1b}"
        no.frame = NSRect(x: 146, y: 8, width: 90, height: 28)
        let handler = ButtonHandler { [weak self] tag in
            self?.close()
            tag == 1 ? onRecord() : onDecline()
        }
        record.tag = 1; no.tag = 0
        record.target = handler; record.action = #selector(ButtonHandler.fire(_:))
        no.target = handler; no.action = #selector(ButtonHandler.fire(_:))
        objc_setAssociatedObject(p, &ActionPanel.handlerKey, handler, .OBJC_ASSOCIATION_RETAIN)
        [title, sub, record, no].forEach(v.addSubview)
        p.orderFrontRegardless()
        panel = p
        NSSound(named: "Glass")?.play()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: autoDismiss, repeats: false) { [weak self] _ in
            self?.close(); onDecline()
        }
    }

    func close() {
        dismissTimer?.invalidate(); dismissTimer = nil
        panel?.orderOut(nil); panel = nil
    }

    /// A transient message that fades after a few seconds.
    func toast(_ text: String, seconds: Double = 4) {
        let p = makePanel(width: 340, height: 44, offsetY: CGFloat(toasts.count) * 52)
        let l = label(text, size: 12, bold: false)
        l.frame = NSRect(x: 14, y: 12, width: 312, height: 20)
        l.lineBreakMode = .byTruncatingTail
        p.contentView!.addSubview(l)
        p.orderFrontRegardless()
        toasts.append(p)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.4; p.animator().alphaValue = 0 }) {
                p.orderOut(nil)
                self?.toasts.removeAll { $0 === p }
            }
        }
    }

    // MARK: Helpers

    private static var handlerKey = 0

    private func makePanel(width: CGFloat, height: CGFloat, offsetY: CGFloat = 0) -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                        styleMask: [.nonactivatingPanel, .borderless, .hudWindow], backing: .buffered, defer: false)
        p.level = .floating
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = .hudWindow; effect.state = .active
        effect.wantsLayer = true; effect.layer?.cornerRadius = 12; effect.layer?.masksToBounds = true
        p.contentView = effect
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.maxX - width - 16, y: f.maxY - height - 16 - offsetY - (panel == nil ? 0 : 110)))
        }
        return p
    }

    private func label(_ text: String, size: CGFloat, bold: Bool) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        return l
    }
}

final class ButtonHandler: NSObject {
    let block: (Int) -> Void
    init(_ block: @escaping (Int) -> Void) { self.block = block }
    @objc func fire(_ sender: NSButton) { block(sender.tag) }
}
