import AppKit

/// After the summary: which vault note to merge into, and which project to link.
final class FileNotePanel: NSObject {
    private var window: NSWindow?
    private var radios: [NSButton] = []
    private var projectPopup: NSPopUpButton?
    private var request: Vault.Request?
    private var completion: ((Vault.Choice?) -> Void)?

    func present(session: Session, request: Vault.Request, completion: @escaping (Vault.Choice?) -> Void) {
        self.request = request
        self.completion = completion
        SpeakerNamingPanel.installEditMenu()
        let w: CGFloat = 480, rowH: CGFloat = 24
        let rows = request.candidates.count + 1
        let listH = CGFloat(rows) * rowH
        let h = listH + 190
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "File the note"
        win.level = .floating
        win.center()
        win.isReleasedWhenClosed = false
        let v = win.contentView!

        let intro = NSTextField(wrappingLabelWithString: "\(session.title ?? session.appName) — \(MarkdownWriter.dateString(session.startedAt)). Merge the summary into a note from that day, or start a new one.")
        intro.font = .systemFont(ofSize: 12); intro.textColor = .secondaryLabelColor
        intro.frame = NSRect(x: 16, y: h - 50, width: w - 32, height: 38)
        v.addSubview(intro)

        var y = h - 60
        let preselect = request.candidates.firstIndex { $0.suggested } ?? request.candidates.count
        for (i, c) in request.candidates.enumerated() {
            y -= rowH
            let r = NSButton(radioButtonWithTitle: c.title, target: self, action: #selector(pick(_:)))
            r.frame = NSRect(x: 16, y: y, width: w - 32, height: rowH); r.tag = i
            r.state = i == preselect ? .on : .off
            v.addSubview(r); radios.append(r)
        }
        y -= rowH
        let fresh = NSButton(radioButtonWithTitle: "New note: \(request.newTitle)", target: self, action: #selector(pick(_:)))
        fresh.frame = NSRect(x: 16, y: y, width: w - 32, height: rowH); fresh.tag = request.candidates.count
        fresh.state = preselect == request.candidates.count ? .on : .off
        v.addSubview(fresh); radios.append(fresh)

        y -= 36
        let pl = NSTextField(labelWithString: "Project:")
        pl.frame = NSRect(x: 16, y: y + 3, width: 70, height: 20)
        let popup = NSPopUpButton(frame: NSRect(x: 86, y: y, width: w - 102, height: 26), pullsDown: false)
        popup.addItem(withTitle: "(keep as is)")
        popup.addItems(withTitles: request.projects)
        if let s = request.suggestedProject, let i = request.projects.firstIndex(of: s) { popup.selectItem(at: i + 1) }
        v.addSubview(pl); v.addSubview(popup)
        projectPopup = popup

        y -= 30
        let al = NSTextField(labelWithString: "Attendees: " + (request.attendees.isEmpty ? "none recognised" : request.attendees.joined(separator: ", ")))
        al.font = .systemFont(ofSize: 11); al.textColor = .secondaryLabelColor
        al.lineBreakMode = .byTruncatingTail
        al.frame = NSRect(x: 16, y: y, width: w - 32, height: 20)
        v.addSubview(al)

        let file = NSButton(title: "File", target: self, action: #selector(file(_:)))
        file.bezelStyle = .rounded; file.keyEquivalent = "\r"
        file.frame = NSRect(x: w - 106, y: 12, width: 90, height: 28)
        let skip = NSButton(title: "Skip", target: self, action: #selector(skip(_:)))
        skip.bezelStyle = .rounded
        skip.frame = NSRect(x: w - 200, y: 12, width: 90, height: 28)
        v.addSubview(file); v.addSubview(skip)
        win.delegate = self
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        window = win
    }

    @objc private func pick(_ sender: NSButton) { for r in radios { r.state = r === sender ? .on : .off } }

    @objc private func file(_ sender: Any?) {
        guard let request else { finish(nil); return }
        let i = radios.firstIndex { $0.state == .on } ?? request.candidates.count
        let existing = i < request.candidates.count ? request.candidates[i].path : nil
        let p = projectPopup?.indexOfSelectedItem ?? 0
        let project = p > 0 && p - 1 < request.projects.count ? request.projects[p - 1] : nil
        finish(Vault.Choice(existingPath: existing, project: project))
    }

    @objc private func skip(_ sender: Any?) { finish(nil) }

    private func finish(_ choice: Vault.Choice?) {
        window?.orderOut(nil); window = nil
        let c = completion; completion = nil
        c?(choice)
    }
}

extension FileNotePanel: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) { if completion != nil { finish(nil) } }
}
