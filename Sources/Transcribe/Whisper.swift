import Foundation

/// whisper.cpp bridge. One model, one fresh state per track so nothing carries between tracks: whisper
/// stores the previous window's prompt on the state, and a far side primed with the last thing you said
/// in your language comes out wrong.
final class WhisperModel {
    private let ctx: OpaquePointer
    let path: String

    init(modelPath: String) throws {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw NSError(domain: "Parlez", code: 1, userInfo: [NSLocalizedDescriptionKey: "Whisper model not found at \(modelPath). Run bootstrap.sh."])
        }
        if ProcessInfo.processInfo.environment["PARLEZ_WHISPER_LOG"] == nil {
            whisper_log_set({ _, _, _ in }, nil)   // whisper's own logging is noisy; failures surface as nil results
        }
        var cp = whisper_context_default_params()
        cp.use_gpu = true
        cp.flash_attn = true
        guard let c = whisper_init_from_file_with_params_no_state(modelPath, cp) else {
            throw NSError(domain: "Parlez", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to load whisper model \(modelPath)"])
        }
        ctx = c
        path = modelPath
        Log.info("Whisper model loaded: \(modelPath)")
    }

    deinit { whisper_free(ctx) }

    struct RawSegment { var start: Double; var end: Double; var text: String; var language: String }

    /// Transcribes one track. Returns segments with times in seconds from the start of `samples`.
    func transcribe(_ samples: [Float], config: WhisperConfig, progress: ((Double) -> Void)? = nil) -> [RawSegment] {
        guard let state = whisper_init_state(ctx) else { Log.error("Whisper: could not create state"); return [] }
        defer { whisper_free_state(state) }

        let threads = config.threads > 0 ? config.threads : max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2))
        let analysis = SpeechAnalysis(samples: samples)
        let chunks = config.chunkSeconds > 0
            ? analysis.chunks(targetSeconds: config.chunkSeconds)
            : [(0, samples.count)]
        var out: [RawSegment] = []
        let total = Double(samples.count)
        var skipped = 0

        for (ci, (start, end)) in chunks.enumerated() {
            progress?(Double(start) / max(1, total))
            // Keep silence away from the model: an empty chunk makes it invent content in a random language.
            guard let (sStart, sEnd) = analysis.speechBounds(in: start..<end, margin: 0.25) else { skipped += 1; continue }
            var chunk = Array(samples[sStart..<sEnd])
            let minLen = Int(kTargetSampleRate * 1.2)
            if chunk.count < minLen { chunk.append(contentsOf: [Float](repeating: 0, count: minLen - chunk.count)) }

            var p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
            p.n_threads = Int32(threads)
            p.no_context = true          // never prime one chunk with the previous one
            p.single_segment = false
            p.print_progress = false; p.print_realtime = false; p.print_special = false; p.print_timestamps = false
            p.translate = config.translateToEnglish
            p.detect_language = false    // true detects and returns without decoding anything
            p.suppress_blank = true
            p.temperature_inc = 0.2
            p.token_timestamps = false
            // "auto" detects and transcribes in one pass, per chunk. A fixed code forces that language.
            let lang: String = config.multilingual ? config.language : (config.language == "auto" ? "en" : config.language)
            let rc: Int32 = lang.withCString { cLang in
                p.language = cLang
                return chunk.withUnsafeBufferPointer { buf in
                    whisper_full_with_state(ctx, state, p, buf.baseAddress, Int32(buf.count))
                }
            }
            guard rc == 0 else { Log.error("Whisper: whisper_full failed (\(rc)) on chunk \(ci)"); continue }

            let detected = String(cString: whisper_lang_str(whisper_full_lang_id_from_state(state)))
            let n = whisper_full_n_segments_from_state(state)
            let offset = Double(sStart) / kTargetSampleRate
            let chunkSeconds = Double(chunk.count) / kTargetSampleRate
            for i in 0..<n {
                let t0 = Double(whisper_full_get_segment_t0_from_state(state, i)) / 100
                let t1 = min(Double(whisper_full_get_segment_t1_from_state(state, i)) / 100, chunkSeconds)
                guard let cText = whisper_full_get_segment_text_from_state(state, i) else { continue }
                let text = String(cString: cText).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, t1 > t0 else { continue }
                out.append(RawSegment(start: offset + t0, end: offset + t1, text: text, language: detected))
            }
        }
        progress?(1)
        Log.info("Whisper: \(chunks.count) chunks, \(skipped) skipped as silence, \(out.count) raw segments")
        return out
    }
}

/// Frame energies for a track, used to find cut points and to tell speech from the track's own noise.
struct SpeechAnalysis {
    static let frameSamples = 320  // 20 ms at 16 kHz
    let rms: [Float]
    let threshold: Float
    let sampleCount: Int

    init(samples: [Float]) {
        sampleCount = samples.count
        let n = samples.count / SpeechAnalysis.frameSamples
        var r = [Float](repeating: 0, count: n)
        samples.withUnsafeBufferPointer { p in
            for f in 0..<n {
                var acc: Float = 0
                let base = f * SpeechAnalysis.frameSamples
                for i in 0..<SpeechAnalysis.frameSamples { let v = p[base + i]; acc += v * v }
                r[f] = (acc / Float(SpeechAnalysis.frameSamples)).squareRoot()
            }
        }
        rms = r
        // Derive the threshold from the track itself: a quiet recording is not written off, and a
        // noisy one is not treated as speech throughout.
        let sorted = r.sorted()
        if sorted.isEmpty { threshold = 0.01 } else {
            let floor = sorted[Int(Double(sorted.count - 1) * 0.2)]
            let loud = sorted[Int(Double(sorted.count - 1) * 0.95)]
            // Speech sits well above the floor; if nothing does, the threshold lands above everything.
            threshold = max(floor * 3.5, 0.0025, min(loud * 0.15, 0.02))
        }
    }

    func isSpeech(frame: Int) -> Bool { frame >= 0 && frame < rms.count && rms[frame] > threshold }

    /// Chunk boundaries of about `targetSeconds`, cut at the quietest point within 3 s of each boundary.
    func chunks(targetSeconds: Double) -> [(Int, Int)] {
        let target = Int(targetSeconds * kTargetSampleRate)
        guard sampleCount > target + target / 4 else { return [(0, sampleCount)] }
        var out: [(Int, Int)] = []
        var start = 0
        let search = Int(3 * kTargetSampleRate)
        while start < sampleCount {
            var end = start + target
            if end + target / 4 >= sampleCount { end = sampleCount }
            else {
                // Smooth over 200 ms (10 frames) and take the minimum.
                let lo = (end - search) / SpeechAnalysis.frameSamples, hi = (end + search) / SpeechAnalysis.frameSamples
                var best = end / SpeechAnalysis.frameSamples, bestE = Float.greatestFiniteMagnitude
                var f = max(lo, 5)
                while f < min(hi, rms.count - 5) {
                    var e: Float = 0
                    for k in (f - 5)..<(f + 5) { e += rms[k] }
                    if e < bestE { bestE = e; best = f }
                    f += 1
                }
                end = best * SpeechAnalysis.frameSamples
            }
            out.append((start, end))
            start = end
        }
        return out
    }

    /// First and last speech sample in a range with `margin` seconds around them, or nil if the range
    /// holds under half a second of speech.
    func speechBounds(in range: Range<Int>, margin: Double) -> (Int, Int)? {
        let f0 = range.lowerBound / SpeechAnalysis.frameSamples
        let f1 = min(rms.count, range.upperBound / SpeechAnalysis.frameSamples)
        guard f1 > f0 else { return nil }
        var first = -1, last = -1, count = 0
        for f in f0..<f1 where rms[f] > threshold {
            if first < 0 { first = f }
            last = f; count += 1
        }
        guard count >= 25 else { return nil }   // 25 frames = 0.5 s of speech
        let m = Int(margin * kTargetSampleRate)
        let s = max(range.lowerBound, first * SpeechAnalysis.frameSamples - m)
        let e = min(range.upperBound, (last + 1) * SpeechAnalysis.frameSamples + m)
        return (s, e)
    }
}

/// Removes what whisper produces that was never said.
enum TranscriptFilter {
    static let stockPhrases: [String] = [
        "thanks for watching", "thank you for watching", "sous-titrage société radio-canada", "sous-titrage st' 501",
        "sous-titres réalisés par", "sous-titrage", "subtitles by", "amara.org", "untertitel", "untertitelung",
        "merci d'avoir regardé", "please subscribe", "like and subscribe", "see you in the next video",
        "à la prochaine", "www.", "transcription par", "subtitled by", "copyright", "all rights reserved",
    ]

    static func normalise(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }
            .map(String.init).joined().split(separator: " ").joined(separator: " ")
    }

    static func clean(_ raw: [WhisperModel.RawSegment], minDuration: Double) -> [WhisperModel.RawSegment] {
        var out: [WhisperModel.RawSegment] = []
        var runText = "", runCount = 0
        var droppedStock = 0, droppedSparse = 0, collapsed = 0
        for var seg in raw {
            let norm = normalise(seg.text)
            guard !norm.isEmpty, seg.end - seg.start >= minDuration else { continue }
            // Stock phrases that are never meeting content.
            if stockPhrases.contains(where: { norm.contains(normalise($0)) }) { droppedStock += 1; continue }
            if seg.text.contains("♪") || norm == "music" || norm == "musique" { droppedStock += 1; continue }
            // A long stretch with almost no words is line noise.
            let words = norm.split(separator: " ").count
            let dur = seg.end - seg.start
            if dur > 5, Double(words) / dur < 0.3 { droppedSparse += 1; continue }
            // A phrase looping inside one segment.
            let (text, didCollapse) = collapseRepeats(seg.text)
            if didCollapse { collapsed += 1; seg.text = text }
            // Identical consecutive segments: keep the first two.
            let key = normalise(seg.text)
            if key == runText { runCount += 1; if runCount > 2 { collapsed += 1; continue } }
            else { runText = key; runCount = 1 }
            out.append(seg)
        }
        if droppedStock + droppedSparse + collapsed > 0 {
            Log.info("Filter: dropped \(droppedStock) stock, \(droppedSparse) sparse, collapsed \(collapsed) repeats")
        }
        return out
    }

    /// Collapses an n-gram (1...8 words) repeated back to back three or more times down to two copies.
    static func collapseRepeats(_ text: String) -> (String, Bool) {
        var words = text.split(separator: " ").map(String.init)
        guard words.count >= 3 else { return (text, false) }
        var changed = false
        var n = 1
        while n <= 8 {
            var i = 0
            while i + n * 3 <= words.count {
                let gram = words[i..<(i + n)].map { normalise($0) }
                var reps = 1
                while i + (reps + 1) * n <= words.count, words[(i + reps * n)..<(i + (reps + 1) * n)].map({ normalise($0) }) == gram { reps += 1 }
                if reps >= 3 {
                    words.removeSubrange((i + 2 * n)..<(i + reps * n))
                    changed = true
                }
                i += 1
            }
            n += 1
        }
        return (words.joined(separator: " "), changed)
    }
}
