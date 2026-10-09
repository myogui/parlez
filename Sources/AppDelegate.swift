import AppKit

/// Menu bar app wiring: detector -> prompt -> recorder -> pipeline, plus the menu.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = Config.load()
    private var statusItem: NSStatusItem!
    private var detector: CallDetector!
    private var pipeline: Pipeline!
    private let recorder = Recorder()
    private let actions = ActionPanel()
    private let overlay = RecordingOverlay()
    private var namingPanel: SpeakerNamingPanel?
    private var filePanel: FileNotePanel?
    private var currentCall: CallDetector.DetectedCall?
    private var pipelineStatus = ""
    private let statusMenuItem = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
    private let recordItem = NSMenuItem(title: "Start Recording", action: #selector(toggleRecording), keyEquivalent: "r")
    private var menuTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.echoToStderr = isatty(STDERR_FILENO) != 0
        Log.info("Parley starting (model: \(config.resolvedModelPath))")
        try? FileManager.default.createDirectory(at: config.recordingsURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: config.notesURL, withIntermediateDirectories: true)

        SpeakerNamingPanel.installEditMenu()
        buildMenu()
        pipeline = Pipeline(config: config)
        pipeline.onProgress = { [weak self] s, text in self?.pipelineStatus = text; self?.refreshMenu() }
        pipeline.onFinished = { [weak self] s in
            guard let self else { return }
            self.pipelineStatus = ""
            self.refreshMenu()
            if s.state == .done { self.actions.toast("Note ready: \(s.title ?? s.appName)") }
            else if s.state == .failed { self.actions.toast("Processing failed: \(s.error ?? "see log")", seconds: 8) }
        }
        pipeline.speakerNamer = { [weak self] session, result, done in
            guard let self else { done([:]); return }
            let panel = SpeakerNamingPanel()
            self.namingPanel = panel
            panel.present(session: session, result: result, knownNames: self.pipeline.store.names) { names in
                self.namingPanel = nil
                done(names)
            }
        }
        pipeline.noteFiler = { [weak self] session, request, done in
            guard let self else { done(nil); return }
            let panel = FileNotePanel()
            self.filePanel = panel
            panel.present(session: session, request: request) { choice in
                self.filePanel = nil
                done(choice)
            }
        }
        recorder.onEvent = { [weak self] text in DispatchQueue.main.async { self?.actions.toast(text) } }

        // Ask at launch, never mid-call: inputNode blocks until the prompt is answered.
        MicRecorder.requestPermission { ok in
            if !ok { Log.warn("Microphone permission not granted") }
        }

        detector = CallDetector(config: config)
        detector.onCallDetected = { [weak self] call in self?.callDetected(call) }
        detector.onCallEnded = { [weak self] in self?.callEnded() }
        detector.start()

        adoptUnfinishedSessions()
        menuTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refreshMenu() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if recorder.isRecording {
            let sem = DispatchSemaphore(value: 0)
            recorder.stop { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 5)
        }
    }

    // MARK: Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Parley")
        let menu = NSMenu()
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        menu.addItem(recordItem)
        menu.addItem(NSMenuItem(title: "Open Notes Folder", action: #selector(openNotes), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "Open Recordings Folder", action: #selector(openRecordings), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Process Unfinished Recordings", action: #selector(processPending), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Reload Config", action: #selector(reloadConfig), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Edit Config…", action: #selector(openConfig), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Show Log", action: #selector(openLog), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Parley", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        refreshMenu()
    }

    private func refreshMenu() {
        if recorder.isRecording {
            statusMenuItem.title = "Recording \(currentCall?.app.name ?? "") \(formatClock(recorder.elapsed))"
            recordItem.title = "Stop Recording"
            statusItem.button?.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            statusItem.button?.contentTintColor = .systemRed
        } else {
            statusMenuItem.title = pipelineStatus.isEmpty ? (detector?.status ?? "Idle") : pipelineStatus
            recordItem.title = "Start Recording"
            statusItem.button?.image = NSImage(systemSymbolName: pipelineStatus.isEmpty ? "waveform.circle" : "waveform.circle.fill", accessibilityDescription: "Parley")
            statusItem.button?.contentTintColor = nil
        }
    }

    @objc private func openNotes() { NSWorkspace.shared.open(config.notesURL) }
    @objc private func openRecordings() { NSWorkspace.shared.open(config.recordingsURL) }
    @objc private func openConfig() { NSWorkspace.shared.open(Config.fileURL) }
    @objc private func openLog() { NSWorkspace.shared.open(Log.fileURL) }
    @objc private func reloadConfig() {
        config = Config.load()
        detector.config = config
        pipeline.config = config
        actions.toast("Config reloaded")
    }
    @objc private func processPending() { adoptUnfinishedSessions(force: true) }

    @objc private func toggleRecording() {
        if recorder.isRecording { stopRecording(reason: "menu") }
        else {
            // Manual start: use the frontmost watched app, else whatever watched app is running.
            let signals = detector.currentSignals()
            let picked = signals.apps.first.map { CallDetector.DetectedCall(app: $0.0, pid: $0.1, reason: "manual") }
            guard let call = picked else {
                actions.toast("No watched meeting app is running", seconds: 5); return
            }
            startRecording(call)
        }
    }

    // MARK: Call flow

    private func callDetected(_ call: CallDetector.DetectedCall) {
        guard !recorder.isRecording else { return }
        if config.autoRecord { startRecording(call); return }
        actions.askToRecord(appName: call.app.name, autoDismiss: config.autoDismissSeconds,
                            onRecord: { [weak self] in self?.startRecording(call) },
                            onDecline: { [weak self] in self?.detector.snooze() })
    }

    private func startRecording(_ call: CallDetector.DetectedCall) {
        guard !recorder.isRecording else { return }
        let session = Session(appName: call.app.name, bundleID: call.app.bundleID, recordingsRoot: config.recordingsURL)
        do {
            try recorder.start(session: session)
        } catch {
            Log.error("Could not start recording: \(error)")
            actions.toast("Could not start recording: \(error.localizedDescription)", seconds: 8)
            return
        }
        currentCall = call
        detector.markCallActive(call)
        if config.showOverlay {
            overlay.levels = { [weak self] in (self?.recorder.mic.meter.level ?? 0, self?.recorder.tap.meter.level ?? 0) }
            overlay.elapsed = { [weak self] in self?.recorder.elapsed ?? 0 }
            overlay.onStop = { [weak self] in self?.stopRecording(reason: "overlay") }
            overlay.show()
        }
        if config.playSound { NSSound(named: "Tink")?.play() }
        refreshMenu()
    }

    private func callEnded() {
        guard recorder.isRecording else { return }
        if config.autoStopOnCallEnd { stopRecording(reason: "call ended") }
        else { actions.toast("Call seems over. Recording continues; stop it from the menu.", seconds: 8) }
    }

    private func stopRecording(reason: String) {
        guard recorder.isRecording else { return }
        Log.info("Stopping recording (\(reason))")
        overlay.hide()
        detector.markCallInactive()
        currentCall = nil
        pipelineStatus = "Finishing recording"
        refreshMenu()
        recorder.stop { [weak self] session in
            guard let self else { return }
            if self.config.playSound { NSSound(named: "Pop")?.play() }
            if session.durationSeconds < self.config.minimumCallSeconds {
                Log.info("Discarding \(session.id): \(Int(session.durationSeconds))s is under minimumCallSeconds")
                session.set(.discarded)
                try? FileManager.default.removeItem(at: session.directoryURL)
                self.pipelineStatus = ""
                self.actions.toast("Short call discarded")
                self.refreshMenu()
                return
            }
            self.actions.toast("Recording saved (\(formatClock(session.durationSeconds))). Transcribing…")
            self.pipeline.process(session)
        }
    }

    /// Anything on disk not marked done belongs to a process that is gone. Pick it up.
    private func adoptUnfinishedSessions(force: Bool = false) {
        let pending = Session.unfinished(in: config.recordingsURL)
        guard !pending.isEmpty else { if force { actions.toast("Nothing to process") }; return }
        for s in pending {
            if s.state == .recording {
                // The writer never patched the wav headers. Repair from file size and treat as recorded.
                repairWavHeader(s.micPath); repairWavHeader(s.callPath)
                s.endedAt = s.startedAt.addingTimeInterval(WavReader.duration(of: s.micPath) ?? 0)
                if s.durationSeconds < config.minimumCallSeconds {
                    s.set(.discarded); continue
                }
                s.set(.recorded)
            }
            Log.info("Adopting unfinished session \(s.id) (\(s.state.rawValue))")
            pipeline.process(s)
        }
        if pending.contains(where: { $0.state != .discarded }) { actions.toast("Resuming \(pending.count) unfinished recording(s)") }
    }

    /// A crash while recording leaves a wav with a zero-length header; rebuild it from the file size.
    private func repairWavHeader(_ path: String) {
        guard let h = FileHandle(forUpdatingAtPath: path) else { return }
        defer { try? h.close() }
        let size = h.seekToEndOfFile()
        guard size > 44 else { return }
        let dataBytes = UInt32(size - 44)
        var riff = (dataBytes + 36).littleEndian, data = dataBytes.littleEndian
        h.seek(toFileOffset: 4); h.write(Data(bytes: &riff, count: 4))
        h.seek(toFileOffset: 40); h.write(Data(bytes: &data, count: 4))
    }
}
