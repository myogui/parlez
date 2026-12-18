import Foundation

/// Transcribes a call while it is being recorded, so something else (a Claude Code session watching
/// the vault) can follow it. Reads the two wavs as the recorder writes them, every few seconds, and
/// appends one JSON line per segment to `<live directory>/<session id>.jsonl`. `current` in the same
/// directory holds the path of the file being written and is removed when the recording stops.
///
/// It never touches the recorder: it reads the files from disk, after the 44-byte header, by size.
/// The header is only patched on close, so it cannot be trusted while recording. The post-call
/// pipeline is unchanged and does not read anything written here.
final class LiveTranscriber {
    struct Line: Codable {
        /// Seconds from the start of the recording.
        var t: Double
        var end: Double
        /// Wall clock, HH:mm:ss.
        var clock: String
        var track: String
        var speaker: String
        var text: String
        var language: String?
    }

    private let config: Config
    private let queue = DispatchQueue(label: "parlez.live", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var model: WhisperModel?
    private var tracks: [Track] = []
    private var session: Session?
    private var out: FileHandle?
    private(set) var fileURL: URL?
    private var lineCount = 0

    /// One recorded file, read incrementally.
    private final class Track {
        let name: String
        let path: String
        let speaker: String
        var offset: UInt64 = 44
        /// Read no further than this; only `replay` lowers it.
        var limit: UInt64 = .max
        /// Samples read but not transcribed yet, starting at `pendingStart` seconds into the track.
        var pending: [Float] = []
        var pendingStart: Double = 0
        init(name: String, path: String, speaker: String) { self.name = name; self.path = path; self.speaker = speaker }
    }

    init(config: Config) { self.config = config }

    static func directory(_ config: Config) -> URL {
        URL(fileURLWithPath: config.live.directory.expandingTilde, isDirectory: true)
    }
    static func pointerURL(_ config: Config) -> URL { directory(config).appendingPathComponent("current") }

    /// Starts following a session that the recorder has just started.
    func start(session: Session, mic: Bool) {
        queue.async { [self] in
            guard self.session == nil else { return }
            do {
                try open(session: session, mic: mic)
                model = try WhisperModel(modelPath: config.resolvedLiveModelPath)
            } catch {
                Log.error("Live transcript off for this call: \(error.localizedDescription)")
                close(reason: "error: \(error.localizedDescription)")
                return
            }
            let t = DispatchSource.makeTimerSource(queue: queue)
            let every = max(5, config.live.intervalSeconds)
            t.schedule(deadline: .now() + every, repeating: every, leeway: .seconds(1))
            t.setEventHandler { [weak self] in self?.tick(final: false) }
            timer = t
            t.resume()
            Log.info("Live transcript: \(fileURL?.path ?? "?") every \(Int(every))s")
        }
    }

    /// Transcribes what is left once the recorder has closed its files, then closes the live file.
    func stop() {
        queue.async { [self] in
            guard session != nil else { return }
            timer?.cancel(); timer = nil
            tick(final: true)
            close(reason: "ended")
        }
    }

    /// Runs over a finished recording as if it were live, chunk after chunk, for testing.
    func replay(session: Session, mic: Bool) throws -> URL {
        var result: Result<URL, Error> = .failure(NSError(domain: "Parlez", code: 9))
        queue.sync {
            do {
                try open(session: session, mic: mic)
                model = try WhisperModel(modelPath: config.resolvedLiveModelPath)
                // Feed the file in interval-sized steps so the cut logic sees what it would see live.
                let step = UInt64(max(5, config.live.intervalSeconds) * kTargetSampleRate) * 2
                for track in tracks { track.limit = 44 + step }
                while tracks.contains(where: { $0.limit < fileSize($0.path) }) {
                    tick(final: false)
                    for track in tracks { track.limit += step }
                }
                for track in tracks { track.limit = .max }
                tick(final: true)
                let url = fileURL!
                close(reason: "ended")
                result = .success(url)
            } catch { close(reason: "error"); result = .failure(error) }
        }
        return try result.get()
    }

    // MARK: Internals

    private func open(session: Session, mic: Bool) throws {
        let dir = LiveTranscriber.directory(config)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(session.id).jsonl")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        out = try FileHandle(forWritingTo: url)
        fileURL = url
        self.session = session
        lineCount = 0
        tracks = []
        if mic { tracks.append(Track(name: "mic", path: session.micPath, speaker: config.speakers.yourName)) }
        tracks.append(Track(name: "call", path: session.callPath, speaker: "Them"))
        writeEvent(["event": "start", "session": session.id, "app": session.appName,
                    "startedAt": ISO8601DateFormatter().string(from: session.startedAt), "you": config.speakers.yourName])
        try? url.path.write(to: LiveTranscriber.pointerURL(config), atomically: true, encoding: .utf8)
    }

    private func close(reason: String) {
        if out != nil { writeEvent(["event": "end", "reason": reason, "lines": "\(lineCount)"]) }
        try? out?.close(); out = nil
        // Only remove the pointer if it still points at this file; a new call may have taken it.
        let pointer = LiveTranscriber.pointerURL(config)
        if let p = try? String(contentsOf: pointer, encoding: .utf8), p == fileURL?.path {
            try? FileManager.default.removeItem(at: pointer)
        }
        session = nil; tracks = []; model = nil
        Log.info("Live transcript closed (\(reason)), \(lineCount) lines")
    }

    private func fileSize(_ path: String) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.uint64Value ?? 0
    }

    /// Reads what each track gained since the last tick, transcribes up to a quiet point and writes the lines.
    private func tick(final: Bool) {
        guard let session, let model else { return }
        var lines: [Line] = []
        for track in tracks {
            readNew(track)
            guard let cut = cutPoint(track.pending, final: final) else { continue }
            let chunk = Array(track.pending[0..<cut])
            let chunkStart = track.pendingStart
            track.pending.removeFirst(cut)
            track.pendingStart += Double(cut) / kTargetSampleRate
            var wc = config.whisper
            wc.chunkSeconds = 0   // one whisper call per live chunk; it is already short
            let raw = TranscriptFilter.clean(model.transcribe(chunk, config: wc), minDuration: wc.minSegmentDuration)
            for r in raw {
                let t = chunkStart + r.start
                lines.append(Line(t: round1(t), end: round1(chunkStart + r.end), clock: clock(session.startedAt.addingTimeInterval(t)),
                                  track: track.name, speaker: track.speaker, text: r.text, language: r.language))
            }
        }
        for line in lines.sorted(by: { $0.t < $1.t }) { write(line) }
    }

    private func readNew(_ track: Track) {
        guard let h = FileHandle(forReadingAtPath: track.path) else { return }
        defer { try? h.close() }
        var end = min(fileSize(track.path), track.limit)
        end -= (end - track.offset) % 2
        guard end > track.offset else { return }
        h.seek(toFileOffset: track.offset)
        let data = h.readData(ofLength: Int(end - track.offset))
        track.offset += UInt64(data.count)
        data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            track.pending.reserveCapacity(track.pending.count + p.count)
            for v in p { track.pending.append(Float(Int16(littleEndian: v)) / 32768) }
        }
    }

    /// Where to cut the pending audio so a word is not split: at the end if the last moment is quiet,
    /// otherwise at the quietest 200 ms in the last 4 s. Nil waits for more audio.
    private func cutPoint(_ s: [Float], final: Bool) -> Int? {
        let n = s.count
        if final { return n > 0 ? n : nil }
        let minimum = Int(3 * kTargetSampleRate)
        guard n >= minimum else { return nil }
        let a = SpeechAnalysis(samples: s)
        let frames = a.rms.count
        let tail = 15   // 300 ms
        if (max(0, frames - tail)..<frames).allSatisfy({ !a.isSpeech(frame: $0) }) { return n }
        // Someone is talking at the end. A long monologue is cut anyway, at its quietest point.
        let maxPending = Int(max(30, config.live.intervalSeconds * 2.5) * kTargetSampleRate)
        let search = 200    // 4 s of 20 ms frames
        var best = -1, bestE = Float.greatestFiniteMagnitude
        var f = max(5, frames - search)
        while f < frames - 5 {
            var e: Float = 0
            for k in (f - 5)..<(f + 5) { e += a.rms[k] }
            if e < bestE { bestE = e; best = f }
            f += 1
        }
        guard best > 0 else { return nil }
        let quiet = bestE / 10 <= a.threshold
        if quiet || n >= maxPending { return best * SpeechAnalysis.frameSamples }
        return nil
    }

    private func write(_ line: Line) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? enc.encode(line) else { return }
        data.append(0x0A)
        out?.write(data)
        lineCount += 1
    }

    private func writeEvent(_ fields: [String: String]) {
        guard var data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        out?.write(data)
    }

    private func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }

    private func clock(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: d)
    }
}
