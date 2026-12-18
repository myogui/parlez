import Foundation

/// transcribe -> identify -> note -> summarise, for one session, on a serial background queue.
/// session.json is written after every step so a crash is resumable from the last finished step.
final class Pipeline {
    var config: Config
    let store = VoiceprintStore()
    private let queue = DispatchQueue(label: "parlez.pipeline", qos: .userInitiated)
    private var model: WhisperModel?
    private var idleTimer: DispatchWorkItem?

    /// Progress for the menu/overlay, on main.
    var onProgress: ((Session, String) -> Void)?
    /// UI hook to name unknown far-end voices. Called on main; must call back once. Nil keeps placeholders.
    var speakerNamer: ((Session, DiarizationResult, @escaping ([Int: String]) -> Void) -> Void)?
    /// UI hook to pick the vault note to merge into. Called on main; must call back once. Nil takes the default.
    var noteFiler: ((Session, Vault.Request, @escaping (Vault.Choice?) -> Void) -> Void)?
    var onFinished: ((Session) -> Void)?

    init(config: Config) { self.config = config }

    private func report(_ s: Session, _ text: String) {
        DispatchQueue.main.async { self.onProgress?(s, text) }
    }

    private func loadModel() throws -> WhisperModel {
        idleTimer?.cancel()
        if let m = model { return m }
        let m = try WhisperModel(modelPath: config.resolvedModelPath)
        model = m
        return m
    }

    private func releaseModelSoon() {
        idleTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.model = nil; Log.info("Whisper model released") }
        idleTimer = w
        queue.asyncAfter(deadline: .now() + 120, execute: w)
    }

    /// Full pipeline, or whatever is left of it according to the session state.
    func process(_ session: Session, fromScratch: Bool = false) {
        queue.async { [self] in
            do {
                try run(session, fromScratch: fromScratch)
            } catch {
                session.error = error.localizedDescription
                session.set(.failed)
                Log.error("Pipeline failed for \(session.id): \(error.localizedDescription)")
                report(session, "Failed: \(error.localizedDescription)")
            }
            releaseModelSoon()
            DispatchQueue.main.async { self.onFinished?(session) }
        }
    }

    /// Redo just the summary from the saved segments.
    func summarizeOnly(_ session: Session) {
        queue.async { [self] in
            guard let segments = session.loadSegments() else {
                Log.error("No segments.json in \(session.directory); run --process instead"); return
            }
            session.set(.summarizing)
            summarize(session, segments: segments)
            fileToVault(session)
            session.set(.done)
            DispatchQueue.main.async { self.onFinished?(session) }
        }
    }

    /// Redo just the filing into the vault from the saved summary.
    func fileOnly(_ session: Session) {
        queue.async { [self] in
            if session.summary == nil { Log.error("No summary in \(session.directory); run --summarize first") }
            else { fileToVault(session) }
            DispatchQueue.main.async { self.onFinished?(session) }
        }
    }

    private func run(_ session: Session, fromScratch: Bool) throws {
        var segments: [Segment]
        let resumable: [SessionState] = [.transcribed, .identifying, .writing, .summarizing]
        if !fromScratch, resumable.contains(session.state), let saved = session.loadSegments() {
            segments = saved
            Log.info("Resuming \(session.id) from \(session.state.rawValue) with \(saved.count) saved segments")
        } else {
            segments = try transcribe(session)
            session.saveSegments(segments)
            session.set(.transcribed)
        }

        if session.state == .transcribed || session.state == .identifying {
            session.set(.identifying)
            segments = identify(session, segments: segments)
            session.saveSegments(segments)
        }

        session.set(.writing)
        session.speakers = MarkdownWriter.speakers(in: segments, yourName: config.speakers.yourName)
        try writeNote(session, segments: segments, summary: session.summary, status: summaryStatusBeforeRun())
        session.save()

        if Summarizer(config: config.summarizer).isEnabled, session.summary == nil {
            session.set(.summarizing)
            summarize(session, segments: segments)
        }
        fileToVault(session)
        session.set(.done)
        if !config.keepAudio {
            try? FileManager.default.removeItem(atPath: session.micPath)
            try? FileManager.default.removeItem(atPath: session.callPath)
        }
        let name = (session.vaultNotePath ?? session.notePath).map { ($0 as NSString).lastPathComponent } ?? session.id
        report(session, session.summary == nil && Summarizer(config: config.summarizer).isEnabled ? "Transcript ready, no summary: \(name)" : "Note ready: \(name)")
    }

    /// Merges the summary into the vault. A failure here is logged, not fatal: the Parlez note exists.
    private func fileToVault(_ session: Session) {
        guard config.vault.isUsable, let summary = session.summary, !summary.isEmpty else { return }
        report(session, "Filing into vault")
        let vault = Vault(config: config.vault, summarizer: Summarizer(config: config.summarizer), yourName: config.speakers.yourName)
        let request = vault.request(for: session)
        var choice: Vault.Choice? = Vault.defaultChoice(request)
        if config.vault.askBeforeFiling, let filer = noteFiler {
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { filer(session, request) { choice = $0; sem.signal() } }
            if sem.wait(timeout: .now() + 15 * 60) == .timedOut { Log.warn("Filing panel timed out; not filed"); return }
        }
        guard let choice else { Log.info("Filing skipped for \(session.id)"); return }
        do { try vault.file(session: session, choice: choice) }
        catch { Log.error("Filing failed: \(error.localizedDescription)"); report(session, "Filing failed: \(error.localizedDescription)") }
    }

    private func summaryStatusBeforeRun() -> String {
        Summarizer(config: config.summarizer).isEnabled ? "Summary pending" : "Summariser off"
    }

    // MARK: Steps

    private func transcribe(_ session: Session) throws -> [Segment] {
        session.set(.transcribing)
        let model = try loadModel()
        var all: [Segment] = []
        let tracks: [(String, String, String)] = [("mic", session.micPath, config.speakers.yourName), ("call", session.callPath, Diarizer.unsplitName)]
        for (track, path, speaker) in tracks {
            guard FileManager.default.fileExists(atPath: path) else { Log.warn("Missing \(path)"); continue }
            let samples = try WavReader.read(path)
            let seconds = Double(samples.count) / kTargetSampleRate
            Log.info(String(format: "Transcribing %@ track: %.1fs", track, seconds))
            let t0 = Date()
            let raw = model.transcribe(samples, config: config.whisper) { [weak self] p in
                self?.report(session, "Transcribing \(track == "mic" ? "you" : "them") \(Int(p * 100))%")
            }
            let cleaned = TranscriptFilter.clean(raw, minDuration: config.whisper.minSegmentDuration)
            let offset = track == "call" ? session.callOffsetSeconds : 0
            all += cleaned.map { Segment(start: $0.start + offset, end: $0.end + offset, text: $0.text, track: track, speaker: speaker, language: $0.language, cluster: nil) }
            let took = Date().timeIntervalSince(t0)
            Log.info(String(format: "Transcribed %@: %d segments in %.1fs (%.1fx realtime)", track, cleaned.count, took, seconds / max(0.01, took)))
        }
        return all.sorted { $0.start < $1.start }
    }

    private func identify(_ session: Session, segments: [Segment]) -> [Segment] {
        let mic = segments.filter { $0.track == "mic" }
        let call = segments.filter { $0.track == "call" }
        report(session, "Identifying speakers")
        let result = Diarizer.identify(callSegments: call, wav: session.callPath, config: config.speakers, store: store)
        var named = result.segments
        if !result.unknown.isEmpty, config.speakers.askToName, let namer = speakerNamer {
            Log.info("\(result.unknown.count) unknown speaker(s); asking")
            let sem = DispatchSemaphore(value: 0)
            var names: [Int: String] = [:]
            DispatchQueue.main.async { namer(session, result) { names = $0; sem.signal() } }
            if sem.wait(timeout: .now() + 15 * 60) == .timedOut { Log.warn("Speaker naming timed out; keeping placeholders") }
            named = Diarizer.apply(names: names, to: result, store: store)
        }
        return (mic + named).sorted { $0.start < $1.start }
    }

    private func writeNote(_ session: Session, segments: [Segment], summary: String?, status: String) throws {
        let notesDir = config.notesURL
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        let md = MarkdownWriter.note(session: session, segments: segments, config: config, summary: summary, summaryStatus: status)
        let target = notesDir.appendingPathComponent(MarkdownWriter.fileName(for: session))
        if let old = session.notePath, old != target.path, FileManager.default.fileExists(atPath: old) {
            try? FileManager.default.removeItem(atPath: old)
        }
        try md.write(to: target, atomically: true, encoding: .utf8)
        session.notePath = target.path
        session.save()
    }

    private func summarize(_ session: Session, segments: [Segment]) {
        report(session, "Summarising")
        let summarizer = Summarizer(config: config.summarizer)
        let transcript = MarkdownWriter.plainTranscript(segments)
        guard transcript.count > 40 else {
            Log.info("Transcript too short to summarise")
            try? writeNote(session, segments: segments, summary: nil, status: "Too short to summarise")
            return
        }
        let meta = "\(session.appName), \(MarkdownWriter.dateString(session.startedAt)), \(formatClock(session.durationSeconds)), speakers: \(session.speakers.joined(separator: ", "))"
        let t0 = Date()
        do {
            let r = try summarizer.summarize(transcript: transcript, meta: meta)
            session.summary = r.body
            if let t = r.title { session.title = t }
            Log.info(String(format: "Summary done in %.0fs: %@", Date().timeIntervalSince(t0), session.title ?? "(no title)"))
            try writeNote(session, segments: segments, summary: r.body, status: "")
        } catch {
            Log.error("Summary failed: \(error.localizedDescription)")
            try? writeNote(session, segments: segments, summary: nil, status: "Summary failed: \(error.localizedDescription). Fix the summariser, then pick \"Retry Missing Summaries\" from the Parlez menu or run Parlez --summarize on the recording folder.")
        }
    }
}
