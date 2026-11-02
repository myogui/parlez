import AppKit

/// Summarised meetings that never reached the vault: file one now (through the filing panel) or hide it.
final class UnfiledNotesPanel: NSObject {
    private var window: NSWindow?
    private var sessions: [Session] = []
    private var root: URL?
    var onFile: ((Session) -> Void)?

    func present(recordingsRoot: URL) {
        root = recordingsRoot
        SpeakerNamingPanel.installEditMenu()
        if window == nil {
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420),
                               styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            win.title = "Unfiled Notes"
            win.minSize = NSSize(width: 480, height: 200)
            win.isReleasedWhenClosed = false
            win.center()
            window = win
        }
        reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// Rebuilds the list from disk; called after a filing finishes.
    func reload() {
        guard let win = window, let root else { return }
        sessions = Session.unfiled(in: root)
        let w = win.contentView?.bounds.width ?? 600, h = win.contentView?.bounds.height ?? 420
        let content = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        content.autoresizingMask = [.width, .height]

        let intro = NSTextField(wrappingLabelWithString: sessions.isEmpty
            ? "Every summarised meeting is in the vault."
            : "These meetings have a summary but were never filed into the vault. File one to pick its note and project, or hide it to keep it out.")
        intro.font = .systemFont(ofSize: 12); intro.textColor = .secondaryLabelColor
        intro.frame = NSRect(x: 16, y: h - 50, width: w - 32, height: 38)
        intro.autoresizingMask = [.width, .minYMargin]
        content.addSubview(intro)

        let rowH: CGFloat = 34
        let listH = CGFloat(sessions.count) * rowH
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: w, height: h - 58))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let list = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: listH))
        list.autoresizingMask = [.width]
        for (i, s) in sessions.enumerated() {
            let y = CGFloat(i) * rowH
            let label = NSTextField(labelWithString: "\(MarkdownWriter.dateString(s.startedAt))   \(s.title ?? s.appName)")
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = s.title
            label.frame = NSRect(x: 16, y: y + 8, width: w - 220, height: 20)
            label.autoresizingMask = [.width]
            let file = NSButton(title: "File…", target: self, action: #selector(file(_:)))
            file.bezelStyle = .rounded; file.tag = i
            file.frame = NSRect(x: w - 196, y: y + 3, width: 84, height: 28)
            file.autoresizingMask = [.minXMargin]
            let hide = NSButton(title: "Hide", target: self, action: #selector(hide(_:)))
            hide.bezelStyle = .rounded; hide.tag = i
            hide.frame = NSRect(x: w - 108, y: y + 3, width: 84, height: 28)
            hide.autoresizingMask = [.minXMargin]
            [label, file, hide].forEach(list.addSubview)
        }
        scroll.documentView = list
        content.addSubview(scroll)
        win.contentView = content
    }

    @objc private func file(_ sender: NSButton) {
        guard sender.tag < sessions.count else { return }
        sender.isEnabled = false
        onFile?(sessions[sender.tag])
    }

    @objc private func hide(_ sender: NSButton) {
        guard sender.tag < sessions.count else { return }
        let s = sessions[sender.tag]
        s.filingHidden = true
        s.save()
        Log.info("Hidden from Unfiled Notes: \(s.id)")
        reload()
    }
}
