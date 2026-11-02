import Foundation

/// Drops the silent stretches of a clip so a sample plays speech, not the pause whisper's timestamps
/// stretched over. A gate on 20 ms frames, relative to the clip's own peak, with a short hangover so
/// syllables keep their tails; gaps shorter than 300 ms stay so the rhythm still sounds natural.
enum ClipTrimmer {
    static func voiced(_ samples: [Float], frameSeconds: Double = 0.02, hangoverSeconds: Double = 0.15, keepGapSeconds: Double = 0.3) -> [Float] {
        let frame = max(1, Int(frameSeconds * kTargetSampleRate))
        let count = samples.count / frame
        guard count > 0 else { return [] }
        var peaks = [Float](repeating: 0, count: count)
        var overall: Float = 0
        for f in 0..<count {
            var p: Float = 0
            for k in (f * frame)..<((f + 1) * frame) { let a = abs(samples[k]); if a > p { p = a } }
            peaks[f] = p; if p > overall { overall = p }
        }
        let threshold = max(0.01, overall * 0.08)
        if threshold <= 0.01 && overall < 0.02 { return samples }   // the whole clip is quiet; nothing to gain
        let hang = Int(hangoverSeconds / frameSeconds), keepGap = Int(keepGapSeconds / frameSeconds)
        var keep = [Bool](repeating: false, count: count)
        var since = Int.max
        for f in 0..<count {
            if peaks[f] >= threshold { since = 0 } else { since = since == Int.max ? Int.max : since + 1 }
            keep[f] = since <= hang
        }
        // Short gaps between voiced runs are kept.
        var f = 0
        while f < count {
            if keep[f] { f += 1; continue }
            var g = f
            while g < count, !keep[g] { g += 1 }
            if f > 0, g < count, g - f <= keepGap { for k in f..<g { keep[k] = true } }
            f = g
        }
        var out: [Float] = []
        out.reserveCapacity(samples.count)
        for f in 0..<count where keep[f] { out += samples[(f * frame)..<((f + 1) * frame)] }
        return out
    }
}
