import AppKit

/// After a call: one row per unknown far-end voice with a Play button and a name field.
final class SpeakerNamingPanel: NSObject {
    private var window: NSWindow?
    private var fields: [(cluster: Int, field: NSTextField)] = []
    private var completion: (([Int: String]) -> Void)?
    private var players: [Process] = []
    private var clipDir: URL?

    func present(session: Session, result: DiarizationResult, knownNames: [String], completion: @escaping ([Int: String]) -> Void) {
        self.completion = completion
        let rows = result.unknown
        let rowH: CGFloat = 36, w: CGFloat = 440
        let h = CGFloat(rows.count) * rowH + 110
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "Who was on the call?"
        win.level = .floating
        win.center()
        win.isReleasedWhenClosed = false
        let v = win.contentView!

        let intro = NSTextField(wrappingLabelWithString: "\(session.appName), \(MarkdownWriter.dateString(session.startedAt)). Name the voices you recognise; Parley remembers them for next time. Leave blank to skip.")
        intro.font = .systemFont(ofSize: 12); intro.textColor = .secondaryLabelColor
        intro.frame = NSRect(x: 16, y: h - 56, width: w - 32, height: 44)
        v.addSubview(intro)

        clipDir = FileManager.default.temporaryDirectory.appendingPathComponent("parley-clips-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: clipDir!, withIntermediateDirectories: true)
        let callSamples = (try? WavReader.read(session.callPath)) ?? []

        for (i, u) in rows.enumerated() {
            let y = h - 70 - CGFloat(i + 1) * rowH
            let name = NSTextField(labelWithString: "\(u.label)  (\(formatClock(u.seconds)))")
            name.frame = NSRect(x: 16, y: y + 8, width: 150, height: 20)
            let play = NSButton(title: "▶︎ Play", target: self, action: #selector(play(_:)))
            play.bezelStyle = .rounded; play.tag = i
            play.frame = NSRect(x: 170, y: y + 4, width: 76, height: 28)
            let field = NSComboBox(frame: NSRect(x: 254, y: y + 5, width: 170, height: 26))
            field.placeholderString = "Name"
            field.addItems(withObjectValues: knownNames)
            field.completes = true
            v.addSubview(name); v.addSubview(play); v.addSubview(field)
            fields.append((u.cluster, field))
            // Pre-cut the sample clip.
            if !callSamples.isEmpty, let dir = clipDir {
                var clip: [Float] = []
                for (s, e) in u.samples {
                    let a = max(0, Int(s * kTargetSampleRate)), b = min(callSamples.count, Int(e * kTargetSampleRate))
                    if b > a { clip += callSamples[a..<b] }
                    if clip.count > Int(8 * kTargetSampleRate) { break }
                }
                try? WavReader.write(clip, to: dir.appendingPathComponent("\(i).wav"))
            }
        }
        let save = NSButton(title: "Save", target: self, action: #selector(save(_:)))
        save.bezelStyle = .rounded; save.keyEquivalent = "\r"
        save.frame = NSRect(x: w - 106, y: 12, width: 90, height: 28)
        let skip = NSButton(title: "Skip", target: self, action: #selector(skip(_:)))
        skip.bezelStyle = .rounded
        skip.frame = NSRect(x: w - 200, y: 12, width: 90, height: 28)
        v.addSubview(save); v.addSubview(skip)
        win.delegate = self
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        window = win
    }

    @objc private func play(_ sender: NSButton) {
        guard let dir = clipDir else { return }
        players.forEach { $0.terminate() }; players.removeAll()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        p.arguments = [dir.appendingPathComponent("\(sender.tag).wav").path]
        try? p.run()
        players.append(p)
    }

    @objc private func save(_ sender: Any?) {
        var names: [Int: String] = [:]
        for (c, f) in fields { let s = f.stringValue.trimmingCharacters(in: .whitespaces); if !s.isEmpty { names[c] = s } }
        finish(names)
    }

    @objc private func skip(_ sender: Any?) { finish([:]) }

    private func finish(_ names: [Int: String]) {
        players.forEach { $0.terminate() }
        if let d = clipDir { try? FileManager.default.removeItem(at: d) }
        window?.orderOut(nil); window = nil
        let c = completion; completion = nil
        c?(names)
    }
}

extension SpeakerNamingPanel: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) { if completion != nil { finish([:]) } }
}
