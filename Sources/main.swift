import AppKit
import Foundation

/// Entry point. With no arguments: the menu bar app. Otherwise one of the CLI modes.
let args = Array(CommandLine.arguments.dropFirst())

func usage() -> Never {
    print("""
    Parlez — local meeting recorder

      Parlez                           menu bar app
      Parlez --selftest [seconds]      record both tracks briefly, report peak levels
      Parlez --taptest <file.wav> [--all]  play a file through afplay, tap it (or all output), compare
      Parlez --transcribe <file.wav>   transcribe any wav
      Parlez --process <folder>        redo everything from the audio
      Parlez --import <file|folder>    transcribe a recording made elsewhere (a phone): a file, or a folder holding one
      Parlez --summarize <folder>      redo just the summary
      Parlez --identify <folder>       redo speaker identification and the summary
      Parlez --file <folder>           redo just the filing into the vault
      Parlez --live <folder>           replay a recording through the live transcript, chunk by chunk
      Parlez --check                   is the summariser backend (ollama) reachable, and what to do if not
      Parlez --overlay [seconds]       preview the recording capsule
      Parlez --endtest                 record with a watched app idle, check the detector sees the call end
    """)
    exit(2)
}

func waitUntil(_ done: () -> Bool, timeout: Double) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !done() {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        if Date() > deadline { return false }
    }
    return true
}

/// Seconds of audio above an amplitude threshold. Measures how much audible sound came through, which
/// is what a capture running fast or slow changes while the padded length stays the same.
func audibleSeconds(_ samples: [Float], threshold: Float = 0.01) -> Double {
    let frame = 320
    var frames = 0
    var i = 0
    while i + frame <= samples.count {
        var peak: Float = 0
        for k in i..<(i + frame) { let a = abs(samples[k]); if a > peak { peak = a } }
        if peak > threshold { frames += 1 }
        i += frame
    }
    return Double(frames) * Double(frame) / kTargetSampleRate
}

func loadSession(_ folder: String) -> Session {
    let url = URL(fileURLWithPath: folder.expandingTilde, isDirectory: true)
    if let s = Session.load(directory: url) { return s }
    // A bare folder with mic.wav and call.wav. Folder names look like "yyyy-MM-dd HH-mm App".
    let name = url.lastPathComponent
    var appName = name
    var started = (try? FileManager.default.attributesOfItem(atPath: url.appendingPathComponent("mic.wav").path)[.creationDate] as? Date) ?? Date()
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH-mm"; f.locale = Locale(identifier: "en_US_POSIX")
    if name.count > 17, let d = f.date(from: String(name.prefix(16))) {
        started = d
        appName = String(name.dropFirst(17)).trimmingCharacters(in: .whitespaces)
    }
    let s = Session(appName: appName, bundleID: "", recordingsRoot: FileManager.default.temporaryDirectory, startedAt: started)
    try? FileManager.default.removeItem(at: s.directoryURL)
    s.id = name
    s.directory = url.path; s.micPath = url.appendingPathComponent("mic.wav").path; s.callPath = url.appendingPathComponent("call.wav").path
    s.state = .recorded
    return s
}

func printOutcome(_ session: Session) {
    print("State: \(session.state.rawValue)")
    if let n = session.notePath { print("Note:  \(n)") }
    if let v = session.vaultNotePath { print("Vault: \(v)") }
    if let e = session.error { print("Error: \(e)") }
}

/// Runs one pipeline step with the panels available, since filing and naming both ask.
func runWithPanels(_ session: Session, _ start: (Pipeline) -> Void) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let pipeline = Pipeline(config: Config.load())
    var namingPanel: SpeakerNamingPanel?
    var filePanel: FileNotePanel?
    pipeline.onProgress = { _, text in print("  \(text)") }
    pipeline.speakerNamer = { s, result, done in
        print("  \(result.unknown.count) unknown voice(s); name them in the panel")
        let panel = SpeakerNamingPanel()
        namingPanel = panel
        panel.present(session: s, result: result, knownNames: pipeline.store.names) { names in namingPanel = nil; done(names) }
    }
    pipeline.noteFiler = { s, request, done in
        print("  pick the vault note in the panel")
        let panel = FileNotePanel()
        filePanel = panel
        panel.present(session: s, request: request) { choice in filePanel = nil; done(choice) }
    }
    pipeline.onFinished = { s in
        printOutcome(s)
        exit(s.state == .done ? 0 : 1)
    }
    start(pipeline)
    app.run()
    exit(0)
}

func selfTest(seconds: Double) {
    let config = Config.load()
    var permission: Bool?
    MicRecorder.requestPermission { permission = $0 }
    _ = waitUntil({ permission != nil }, timeout: 120)
    print("Microphone permission: \(permission == true ? "granted" : "DENIED (grant it to this terminal in System Settings > Privacy > Microphone)")")
    let detector = CallDetector(config: config)
    let signals = detector.currentSignals()
    print("Input running: \(signals.inputRunning) \(signals.inputs)")
    print("Watched apps running: \(signals.apps.map { "\($0.0.name) (\($0.1))" })")
    print("Call assertions: \(signals.callAssertions.map { $0.name })")
    let bundle = signals.apps.first?.0.bundleID ?? ""
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("parlez-selftest-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let session = Session(appName: signals.apps.first?.0.name ?? "Selftest", bundleID: bundle, recordingsRoot: dir)
    print("Recording \(Int(seconds))s to \(session.directory) (tap over '\(bundle.isEmpty ? "nothing: no watched app running" : bundle)')")
    let recorder = Recorder()
    recorder.onEvent = { print("  event: \($0)") }
    try! recorder.start(session: session)
    let start = Date()
    var lastPrint = 0
    _ = waitUntil({
        let e = Int(Date().timeIntervalSince(start))
        if e != lastPrint { lastPrint = e; print(String(format: "  %2ds  you %.2f  them %.2f", e, recorder.mic.meter.level, recorder.tap.meter.level)) }
        return Date().timeIntervalSince(start) >= seconds
    }, timeout: seconds + 5)
    var done = false
    recorder.stop { _ in done = true }
    _ = waitUntil({ done }, timeout: 15)
    let mic = (try? WavReader.read(session.micPath)) ?? []
    let call = (try? WavReader.read(session.callPath)) ?? []
    print(String(format: "mic.wav  %.1fs  peak %.3f  audible %.1fs  device changes %d", Double(mic.count) / kTargetSampleRate, recorder.mic.meter.overallPeak, audibleSeconds(mic), recorder.mic.deviceChanges))
    print(String(format: "call.wav %.1fs  peak %.3f  audible %.1fs  rate %.0f Hz  rebuilds %d  dropped %d", Double(call.count) / kTargetSampleRate, recorder.tap.meter.overallPeak, audibleSeconds(call), recorder.tap.measuredRate, recorder.tap.rebuilds, recorder.tap.droppedFrames))
    print("Files kept in \(session.directory)")
    exit(0)
}

/// Records while a watched app is open but not in a call, and checks the detector reports the call
/// over within `callEndSeconds`. This is the auto-stop path. Parlez's own microphone capture keeps
/// the input device "running", which once made the detector think every call lasted until the app quit.
func endTest() {
    let config = Config.load()
    let detector = CallDetector(config: config)
    let signals = detector.currentSignals()
    guard let (app, pid) = signals.apps.first else { print("Open a watched app first (Teams, Zoom, ...), not in a call"); exit(1) }
    guard signals.callAssertions.isEmpty else { print("A call is in progress (\(signals.callAssertions.map { $0.name })); this test needs the app idle"); exit(1) }
    print("Mic users before recording: \(signals.micUsers.sorted()) (this process is \(getpid()))")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("parlez-endtest-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let session = Session(appName: app.name, bundleID: app.bundleID, recordingsRoot: dir)
    let recorder = Recorder()
    try! recorder.start(session: session)
    var ended: Date?
    detector.onCallEnded = { ended = Date() }
    detector.markCallActive(CallDetector.DetectedCall(app: app, pid: pid, reason: "endtest"))
    detector.start()
    print("Recording with \(app.name) (pid \(pid)) idle. The call should be reported over after \(Int(config.callEndSeconds))s.")
    let start = Date()
    let limit = config.callEndSeconds + 20
    var lastPrint = -1
    _ = waitUntil({
        let e = Int(Date().timeIntervalSince(start))
        if e != lastPrint && e % 5 == 0 {
            lastPrint = e
            let s = detector.currentSignals()
            print("  \(e)s  input running: \(s.inputRunning) \(s.inputs)  mic users: \(s.micUsers.sorted())  status: \(detector.status)")
        }
        return ended != nil
    }, timeout: limit)
    var done = false
    recorder.stop { _ in done = true }
    _ = waitUntil({ done }, timeout: 15)
    try? FileManager.default.removeItem(at: dir)
    if let e = ended {
        print(String(format: "PASS: call reported over after %.0fs", e.timeIntervalSince(start)))
        exit(0)
    }
    print("FAIL: the detector still thinks the call is live after \(Int(limit))s (status: \(detector.status))")
    exit(1)
}

/// Plays a file through afplay, taps afplay, and compares audible seconds in versus out.
/// `all` taps everything the Mac plays (the Record Audio Output path) instead of afplay alone.
func tapTest(file: String, all: Bool = false) {
    let path = file.expandingTilde
    guard let source = try? WavReader.read(path) else { print("Cannot read \(path)"); exit(1) }
    let sourceSeconds = Double(source.count) / kTargetSampleRate
    let sourceAudible = audibleSeconds(source)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("parlez-taptest-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let outURL = dir.appendingPathComponent("tap.wav")

    let player = Process()
    player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    player.arguments = [path]
    // afplay has no bundle id; the recorder matches it through the PID.
    let tap = ProcessTapRecorder()
    tap.onEvent = { print("  event: \($0)") }
    try! player.run()
    // Give CoreAudio a moment to register the process object, then tap it by pid.
    Thread.sleep(forTimeInterval: 0.3)
    try! tap.start(url: outURL, bundleID: all ? ProcessTapRecorder.allOutput : "pid:\(player.processIdentifier)", startRef: Date())
    print(String(format: "Playing %.1fs (%.1fs audible) via afplay pid %d", sourceSeconds, sourceAudible, player.processIdentifier))
    let start = Date()
    _ = waitUntil({ !player.isRunning || Date().timeIntervalSince(start) > sourceSeconds + 10 }, timeout: sourceSeconds + 15)
    Thread.sleep(forTimeInterval: 0.5)
    var done = false
    tap.stop { done = true }
    _ = waitUntil({ done }, timeout: 15)
    let captured = (try? WavReader.read(outURL.path)) ?? []
    let capSeconds = Double(captured.count) / kTargetSampleRate
    let capAudible = audibleSeconds(captured)
    let ratio = sourceAudible > 0 ? capAudible / sourceAudible : 0
    print(String(format: "Captured %.1fs, audible %.1fs. Audible ratio %.2f (healthy > 0.90). Rate %.0f Hz, rebuilds %d, dropped %d, padded %.1fs",
                 capSeconds, capAudible, ratio, tap.measuredRate, tap.rebuilds, tap.droppedFrames, tap.paddedSeconds))
    print("Capture: \(outURL.path)")
    exit(ratio > 0.9 ? 0 : 1)
}

switch args.first {
case nil:
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()

case "--selftest":
    selfTest(seconds: args.count > 1 ? Double(args[1]) ?? 10 : 10)

case "--taptest":
    guard args.count > 1 else { usage() }
    tapTest(file: args[1], all: args.dropFirst(2).contains("--all"))

case "--transcribe":
    guard args.count > 1 else { usage() }
    let config = Config.load()
    do {
        let samples = try WavReader.read(args[1].expandingTilde)
        print(String(format: "Read %.1fs. Loading model…", Double(samples.count) / kTargetSampleRate))
        let model = try WhisperModel(modelPath: config.resolvedModelPath)
        let t0 = Date()
        let raw = model.transcribe(samples, config: config.whisper) { p in
            FileHandle.standardError.write("\r  \(Int(p * 100))%".data(using: .utf8)!)
        }
        FileHandle.standardError.write("\n".data(using: .utf8)!)
        let segs = TranscriptFilter.clean(raw, minDuration: config.whisper.minSegmentDuration)
        for s in segs { print("[\(formatClock(s.start)) → \(formatClock(s.end))] (\(s.language)) \(s.text)") }
        print(String(format: "%d segments in %.1fs (%.1fx realtime)", segs.count, Date().timeIntervalSince(t0), Double(samples.count) / kTargetSampleRate / max(0.01, Date().timeIntervalSince(t0))))
    } catch { print("Error: \(error.localizedDescription)"); exit(1) }

case "--process":
    guard args.count > 1 else { usage() }
    let session = loadSession(args[1])
    runWithPanels(session) { $0.process(session, fromScratch: true) }

case "--import":
    guard args.count > 1 else { usage() }
    let url = URL(fileURLWithPath: args[1].expandingTilde)
    var isDir: ObjCBool = false
    FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
    let session: Session
    do { session = isDir.boolValue ? try AudioImport.adopt(folder: url) : try AudioImport.importFile(url, into: Config.load().recordingsURL) }
    catch { print("Import failed: \(error.localizedDescription)"); exit(1) }
    print("Imported into \(session.directory)")
    runWithPanels(session) { $0.process(session) }

case "--summarize":
    guard args.count > 1 else { usage() }
    let session = loadSession(args[1])
    runWithPanels(session) { $0.summarizeOnly(session) }

case "--identify":
    // Re-run speaker identification and the summary from the saved transcript, with the naming panel.
    guard args.count > 1 else { usage() }
    let session = loadSession(args[1])
    guard session.loadSegments() != nil else { print("No segments.json in that folder; run --process first"); exit(1) }
    session.summary = nil
    session.state = .transcribed
    session.save()
    runWithPanels(session) { $0.process(session, fromScratch: false) }

case "--live":
    guard args.count >= 2 else { usage() }
    let session = loadSession(args[1])
    let cfg = Config.load()
    let hasMic = FileManager.default.fileExists(atPath: session.micPath)
    let t0 = Date()
    do {
        let url = try LiveTranscriber(config: cfg).replay(session: session, mic: hasMic)
        print(String(format: "Live transcript in %.0fs: %@", Date().timeIntervalSince(t0), url.path))
        exit(0)
    } catch { print("Live replay failed: \(error.localizedDescription)"); exit(1) }
case "--check":
    let config = Config.load()
    let summarizer = Summarizer(config: config.summarizer)
    guard summarizer.isEnabled else { print("Summariser is off (summarizer.backend = \(config.summarizer.backend), enabled = \(config.summarizer.enabled))"); exit(0) }
    if let problem = summarizer.problem() { print("Summariser unavailable: \(problem)"); exit(1) }
    print("Summariser ready: \(config.summarizer.backend), model \(config.summarizer.model)")
    let missing = Session.missingSummary(in: config.recordingsURL)
    if !missing.isEmpty { print("\(missing.count) finished recording(s) have no summary; pick \"Retry Missing Summaries\" from the menu or run --summarize on each:"); missing.forEach { print("  \($0.directory)") } }
    exit(0)

case "--file":
    guard args.count > 1 else { usage() }
    let session = loadSession(args[1])
    guard session.summary != nil else { print("No summary in that folder; run --summarize first"); exit(1) }
    runWithPanels(session) { $0.fileOnly(session) }

case "--endtest":
    endTest()

case "--overlay":
    let seconds = args.count > 1 ? Double(args[1]) ?? 10 : 10
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let overlay = RecordingOverlay()
    let start = Date()
    var phase: Float = 0
    overlay.elapsed = { Date().timeIntervalSince(start) }
    overlay.levels = { phase += 0.3; return (abs(sin(phase)) * 0.8, abs(cos(phase * 0.7)) * 0.6) }
    overlay.onStop = { exit(0) }
    overlay.show()
    _ = waitUntil({ Date().timeIntervalSince(start) >= seconds }, timeout: seconds + 1)
    overlay.hide()

default:
    usage()
}
