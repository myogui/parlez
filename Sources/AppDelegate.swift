import AppKit
import UniformTypeIdentifiers

/// Menu bar app wiring: detector -> prompt -> recorder -> pipeline, plus the menu.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = Config.load()
    private var statusItem: NSStatusItem!
    private var detector: CallDetector!
    private var pipeline: Pipeline!
    private let recorder = Recorder()
    /// Rebuilt on config reload; the one following the current call keeps running until it stops.
    private lazy var live = LiveTranscriber(config: config)
    private let actions = ActionPanel()
    private let overlay = RecordingOverlay()
    private let notifier = Notifier()
    private let unfiledPanel = UnfiledNotesPanel()
    /// Sessions the user is acting on right now (Unfiled Notes window, a late notification answer); they skip the notification.
    private var askDirectly: Set<String> = []
    /// Folders or files being converted, so a second "Process Unfinished" does not convert them twice.
    private var importing: Set<String> = []
    private var namingPanel: SpeakerNamingPanel?
    private var filePanel: FileNotePanel?
    private var currentCall: CallDetector.DetectedCall?
    private var pipelineStatus = ""
    private let statusMenuItem = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
    private let recordItem = NSMenuItem(title: "Start Recording", action: #selector(toggleRecording), keyEquivalent: "r")
    private let recordOutputItem = NSMenuItem(title: "Record Audio Output", action: #selector(recordOutput), keyEquivalent: "")
    private let autoRecordItem = NSMenuItem(title: "Auto-record Calls", action: #selector(toggleAutoRecord), keyEquivalent: "")
    private let autoStopItem = NSMenuItem(title: "Auto-stop When Call Ends", action: #selector(toggleAutoStop), keyEquivalent: "")
    private let liveItem = NSMenuItem(title: "Live Transcript", action: #selector(toggleLive), keyEquivalent: "")
    /// Shown under the status while the summariser backend is down, so the warning outlives the toast.
    private let summarizerItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var summarizerProblem: String?
    private var menuTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.echoToStderr = isatty(STDERR_FILENO) != 0
        Log.info("Parlez starting (model: \(config.resolvedModelPath))")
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
            if self.unfiledPanel.isVisible { self.unfiledPanel.reload() }
            if s.state == .done, (s.summary ?? "").isEmpty, Summarizer(config: self.config.summarizer).isEnabled {
                self.checkSummarizer(toastWhenFine: false)
                self.actions.toast("Transcript ready, but no summary and nothing filed in the vault. Fix the summariser, then \"Retry Missing Summaries\".", seconds: 12)
            } else if s.state == .done { self.actions.toast("Note ready: \(s.title ?? s.appName)") }
            else if s.state == .failed { self.actions.toast("Processing failed: \(s.error ?? "see log")", seconds: 8) }
        }
        // Both questions arrive as system notifications; the panels open only when asked for (or when
        // notifications are off). 14 minutes unanswered counts as a dismiss, before the pipeline's 15.
        notifier.start()
        notifier.onLateAnswer = { [weak self] kind, folder, response in self?.lateAnswer(kind, folder: folder, response) }
        pipeline.speakerNamer = { [weak self] session, result, done in
            guard let self else { done([:]); return }
            let n = result.unknown.count
            let present = {
                let panel = SpeakerNamingPanel()
                self.namingPanel = panel
                panel.present(session: session, result: result, knownNames: self.pipeline.store.names) { names in
                    self.namingPanel = nil
                    done(names)
                }
            }
            // A late "Name Voices…" reruns the meeting with the user at the screen: open the panel straight away.
            if self.askDirectly.contains(session.id) { present(); return }
            self.notifier.ask(.speakers, session: session, title: "\(n) unknown voice\(n == 1 ? "" : "s") on the \(session.appName) call",
                              body: "Name them so Parlez recognises them next time.", expiry: 14 * 60) { response in
                if response == .open { present() } else { done([:]) }
            }
        }
        pipeline.noteFiler = { [weak self] session, request, done in
            guard let self else { done(nil); return }
            let present = {
                let panel = FileNotePanel()
                self.filePanel = panel
                panel.present(session: session, request: request) { choice in
                    self.filePanel = nil
                    done(choice)
                }
            }
            // Picked from the Unfiled Notes window or a late answer: the user is there, so open the panel straight away.
            if self.askDirectly.remove(session.id) != nil { present(); return }
            let choice = Vault.defaultChoice(request)
            let into = choice.existingPath.flatMap { p in request.candidates.first { $0.path == p }?.title } ?? "new note \(request.newTitle)"
            let project = choice.project.map { ", linked to \($0)" } ?? ", no project"
            self.notifier.ask(.filing, session: session, title: "File \(session.title ?? session.appName)?",
                              body: "Save into \(into)\(project). Choose… to pick another note or project.",
                              expiry: 14 * 60, onExpiry: .primary) { response in
                switch response {
                case .primary: done(choice)
                case .dismiss: done(nil)
                case .open: present()
                }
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
        checkSummarizer(toastWhenFine: false)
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
        statusItem.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Parlez")
        let menu = NSMenu()
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        summarizerItem.isEnabled = false
        summarizerItem.isHidden = true
        menu.addItem(summarizerItem)
        menu.addItem(.separator())
        menu.addItem(recordItem)
        menu.addItem(recordOutputItem)
        menu.addItem(autoRecordItem)
        menu.addItem(autoStopItem)
        menu.addItem(liveItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Open Notes Folder", action: #selector(openNotes), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "Open Recordings Folder", action: #selector(openRecordings), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Import Recording…", action: #selector(importRecording), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Process Unfinished Recordings", action: #selector(processPending), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Retry Missing Summaries", action: #selector(retrySummaries), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Unfiled Notes…", action: #selector(showUnfiled), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Reload Config", action: #selector(reloadConfig), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Edit Config…", action: #selector(openConfig), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Show Log", action: #selector(openLog), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Parlez", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        refreshMenu()
    }

    private func refreshMenu() {
        autoRecordItem.state = config.autoRecord ? .on : .off
        autoStopItem.state = config.autoStopOnCallEnd ? .on : .off
        liveItem.state = config.live.enabled ? .on : .off
        summarizerItem.isHidden = summarizerProblem == nil
        summarizerItem.title = summarizerProblem.map { "⚠︎ Summariser off: " + $0 } ?? ""
        if recorder.isRecording {
            statusMenuItem.title = "Recording \(currentCall?.app.name ?? "audio output") \(formatClock(recorder.elapsed))"
            recordItem.title = "Stop Recording"
            recordOutputItem.isHidden = true
            statusItem.button?.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            statusItem.button?.contentTintColor = .systemRed
        } else {
            statusMenuItem.title = pipelineStatus.isEmpty ? (detector?.status ?? "Idle") : pipelineStatus
            recordItem.title = "Start Recording"
            recordOutputItem.isHidden = false
            statusItem.button?.image = NSImage(systemSymbolName: pipelineStatus.isEmpty ? "waveform.circle" : "waveform.circle.fill", accessibilityDescription: "Parlez")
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
        if !recorder.isRecording { live = LiveTranscriber(config: config) }
        actions.toast("Config reloaded")
        checkSummarizer(toastWhenFine: true)
    }
    @objc private func showUnfiled() {
        guard config.vault.isUsable else { actions.toast("No vault configured"); return }
        unfiledPanel.onFile = { [weak self] session in
            guard let self else { return }
            self.askDirectly.insert(session.id)
            self.pipeline.fileOnly(session)
        }
        unfiledPanel.present(recordingsRoot: config.recordingsURL)
    }
    /// The pipeline has moved on: placeholders kept, or the note filed into the suggestion. "Name Voices…"
    /// reruns identification and the summary (filing merges into the same note, without duplicates);
    /// "Choose…" redoes the filing. Saving or dismissing late changes nothing.
    private func lateAnswer(_ kind: Notifier.Kind, folder: String, _ response: Notifier.Response) {
        guard response == .open else { return }
        guard let session = Session.load(directory: URL(fileURLWithPath: folder, isDirectory: true)) else {
            actions.toast("That recording is gone", seconds: 5); return
        }
        guard ![.recording, .transcribing, .identifying, .writing, .summarizing].contains(session.state) else {
            actions.toast("Still processing that meeting; answer when it asks again", seconds: 6); return
        }
        askDirectly.insert(session.id)
        switch kind {
        case .speakers:
            guard session.loadSegments() != nil else { askDirectly.remove(session.id); return }
            Log.info("Late answer: naming voices for \(session.id)")
            session.summary = nil
            session.state = .transcribed
            session.save()
            pipeline.process(session)
        case .filing:
            Log.info("Late answer: filing \(session.id)")
            pipeline.fileOnly(session)
        }
    }

    @objc private func importRecording() {
        let panel = NSOpenPanel()
        panel.title = "Import a recording"
        panel.allowedContentTypes = AudioImport.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        let root = config.recordingsURL
        for url in panel.urls { runImport(url.lastPathComponent, key: url.path) { try AudioImport.importFile(url, into: root) } }
    }

    /// Converts off the main thread (a three-hour file takes a while), then hands the session to the pipeline.
    private func runImport(_ name: String, key: String, _ work: @escaping () throws -> Session) {
        importing.insert(key)
        actions.toast("Importing \(name)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try work() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.importing.remove(key)
                switch result {
                case .success(let session): self.pipeline.process(session)
                case .failure(let error):
                    Log.error("Import failed for \(name): \(error.localizedDescription)")
                    self.actions.toast("Import failed: \(error.localizedDescription)", seconds: 10)
                }
            }
        }
    }

    @objc private func processPending() { adoptUnfinishedSessions(force: true) }

    /// Summarise (and file) finished recordings whose summary never came, oldest first.
    @objc private func retrySummaries() {
        let pending = Session.missingSummary(in: config.recordingsURL)
        guard !pending.isEmpty else { actions.toast("Every finished recording has a summary"); return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let problem = Summarizer(config: self.config.summarizer).problem()
            DispatchQueue.main.async {
                self.summarizerProblem = problem; self.refreshMenu()
                if let problem { self.actions.toast("Not retried: \(problem)", seconds: 12); return }
                self.actions.toast("Summarising \(pending.count) recording\(pending.count == 1 ? "" : "s") without a summary")
                for s in pending { self.pipeline.summarizeOnly(s) }
            }
        }
    }

    /// Asks the summariser backend whether it can answer, off the main thread, and warns if not. The
    /// warning stays in the menu until a later check passes.
    private func checkSummarizer(toastWhenFine: Bool) {
        let summarizer = Summarizer(config: config.summarizer)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let problem = summarizer.problem()
            DispatchQueue.main.async {
                guard let self else { return }
                let changed = problem != self.summarizerProblem
                self.summarizerProblem = problem
                self.refreshMenu()
                if let problem {
                    if changed { Log.warn("Summariser unavailable: \(problem)") }
                    self.actions.toast("Summariser off: \(problem)", seconds: 12)
                } else if toastWhenFine || changed {
                    if changed { Log.info("Summariser reachable again") }
                    if toastWhenFine { self.actions.toast("Summariser is ready") }
                }
            }
        }
    }

    // Both toggles write straight to config.json so the choice survives a relaunch and a "Reload Config".
    @objc private func toggleAutoRecord() {
        config.autoRecord.toggle(); config.save(); detector.config = config; pipeline.config = config
        actions.toast(config.autoRecord ? "Calls will be recorded without asking" : "Parlez will ask before recording")
        refreshMenu()
    }
    @objc private func toggleAutoStop() {
        config.autoStopOnCallEnd.toggle(); config.save(); detector.config = config; pipeline.config = config
        actions.toast(config.autoStopOnCallEnd ? "Recording stops when the call ends" : "Recording continues until you stop it")
        refreshMenu()
    }

    @objc private func toggleLive() {
        config.live.enabled.toggle(); config.save(); detector.config = config; pipeline.config = config
        if !recorder.isRecording { live = LiveTranscriber(config: config) }
        else if config.live.enabled, let s = recorder.session { live.start(session: s, mic: s.micPath.isEmpty == false && FileManager.default.fileExists(atPath: s.micPath)) }
        actions.toast(config.live.enabled ? "Live transcript on: \(LiveTranscriber.directory(config).path)" : "Live transcript off from the next call")
        refreshMenu()
    }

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
        guard begin(session, mic: true) else { return }
        currentCall = call
        detector.markCallActive(call)
        afterStart()
    }

    /// Everything the Mac plays, no mic, no call to watch: runs until stopped from the menu or the overlay.
    @objc private func recordOutput() {
        guard !recorder.isRecording else { return }
        let session = Session(appName: "Audio output", bundleID: ProcessTapRecorder.allOutput, recordingsRoot: config.recordingsURL)
        guard begin(session, mic: false) else { return }
        actions.toast("Recording what the Mac plays. Stop it from the menu.", seconds: 6)
        afterStart()
    }

    private func begin(_ session: Session, mic: Bool) -> Bool {
        do {
            try recorder.start(session: session, mic: mic)
            if config.live.enabled { live.start(session: session, mic: mic) }
            return true
        } catch {
            Log.error("Could not start recording: \(error)")
            actions.toast("Could not start recording: \(error.localizedDescription)", seconds: 8)
            return false
        }
    }

    private func afterStart() {
        if config.showOverlay {
            overlay.levels = { [weak self] in (self?.recorder.mic.meter.level ?? 0, self?.recorder.tap.meter.level ?? 0) }
            overlay.elapsed = { [weak self] in self?.recorder.elapsed ?? 0 }
            overlay.onStop = { [weak self] in self?.stopRecording(reason: "overlay") }
            overlay.show()
        }
        if config.playSound { NSSound(named: "Tink")?.play() }
        refreshMenu()
        // While the call is still on there is time to start ollama; after it the note comes without a summary.
        checkSummarizer(toastWhenFine: false)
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
        let following = live
        recorder.stop { [weak self] session in
            // The wavs are closed: the live transcript reads the last of them, then ends.
            following.stop()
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
        let folders = AudioImport.pending(in: config.recordingsURL).filter { !importing.contains($0.path) }
        for folder in folders { runImport(folder.lastPathComponent, key: folder.path) { try AudioImport.adopt(folder: folder) } }
        let pending = Session.unfinished(in: config.recordingsURL)
        guard !pending.isEmpty else { if force && folders.isEmpty { actions.toast("Nothing to process") }; return }
        for s in pending {
            if s.state == .recording {
                // The writer never patched the wav headers. Repair from file size and treat as recorded.
                repairWavHeader(s.micPath); repairWavHeader(s.callPath)
                // An output recording has no mic track; the longer track is the recording's length.
                s.endedAt = s.startedAt.addingTimeInterval(max(WavReader.duration(of: s.micPath) ?? 0, WavReader.duration(of: s.callPath) ?? 0))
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
