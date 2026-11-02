import Foundation

/// A far-end voice the store does not know yet. Offered to the user for naming after the call.
struct UnknownSpeaker {
    var cluster: Int
    var label: String
    var centroid: [Double]
    var seconds: Double
    /// A few (start, end) ranges on the call track to play as a sample.
    var samples: [(Double, Double)]
    /// A weak voiceprint match offered as a prefilled guess rather than applied silently.
    var suggestion: String?
}

struct DiarizationResult {
    var segments: [Segment]
    var unknown: [UnknownSpeaker]
}

/// Clusters far-end segments by voice and matches clusters against saved voiceprints.
/// With no embedder configured the far side stays one speaker, "Them".
enum Diarizer {
    static let unsplitName = "Them"

    static func identify(callSegments: [Segment], wav: String, config: SpeakersConfig, store: VoiceprintStore) -> DiarizationResult {
        var segs = callSegments
        // Start clean: a rerun must not inherit clusters or names from an earlier pass.
        for i in segs.indices { segs[i].cluster = nil; segs[i].speaker = unsplitName }
        guard config.enabled, !config.embedderCommand.isEmpty, !segs.isEmpty else {
            for i in segs.indices { segs[i].speaker = unsplitName; segs[i].cluster = nil }
            return DiarizationResult(segments: segs, unknown: [])
        }
        let embeddings: [[Double]?]
        do {
            embeddings = try Embedder.embed(command: config.embedderCommand, wav: wav, segments: segs.map { ($0.start, $0.end) })
        } catch {
            Log.error("Embedder failed, leaving far side unsplit: \(error.localizedDescription)")
            for i in segs.indices { segs[i].speaker = unsplitName }
            return DiarizationResult(segments: segs, unknown: [])
        }
        guard embeddings.count == segs.count else {
            Log.error("Embedder returned \(embeddings.count) embeddings for \(segs.count) segments")
            for i in segs.indices { segs[i].speaker = unsplitName }
            return DiarizationResult(segments: segs, unknown: [])
        }

        // Average-linkage agglomerative clustering on a precomputed similarity matrix, merged with the
        // Lance-Williams update so a thousand segments cluster in about a second.
        var items: [(index: Int, emb: [Double])] = []
        for (i, e) in embeddings.enumerated() { if let e { items.append((i, normalised(e))) } }
        let n = items.count
        var sim = [Double](repeating: 0, count: n * n)
        for a in 0..<n { for b in (a + 1)..<n { let v = cosine(items[a].emb, items[b].emb); sim[a * n + b] = v; sim[b * n + a] = v } }
        var alive = [Bool](repeating: true, count: n)
        var members: [[Int]] = items.map { [$0.index] }
        let threshold = max(0.5, config.matchThreshold)
        while true {
            var best = (-1.0, -1, -1)
            for a in 0..<n where alive[a] { for b in (a + 1)..<n where alive[b] { let v = sim[a * n + b]; if v > best.0 { best = (v, a, b) } } }
            guard best.0 >= threshold, best.1 >= 0 else { break }
            let (_, a, b) = best
            let wa = Double(members[a].count), wb = Double(members[b].count)
            for k in 0..<n where alive[k] && k != a && k != b {
                let v = (wa * sim[a * n + k] + wb * sim[b * n + k]) / (wa + wb)
                sim[a * n + k] = v; sim[k * n + a] = v
            }
            members[a] += members[b]; members[b] = []
            alive[b] = false
        }
        var clusters: [(members: [Int], centroid: [Double])] = []
        for a in 0..<n where alive[a] {
            var c = [Double](repeating: 0, count: items[0].emb.count)
            for m in members[a] { let e = normalised(embeddings[m]!); for d in 0..<c.count { c[d] += e[d] } }
            clusters.append((members[a], normalised(c)))
        }
        // Short noisy segments spawn a long tail of tiny clusters. Keep the voices that actually spoke
        // and fold the rest into the nearest major voice, so the user is asked about people, not noise.
        func seconds(_ c: (members: [Int], centroid: [Double])) -> Double { c.members.reduce(0.0) { $0 + segs[$1].end - segs[$1].start } }
        let totalSeconds = clusters.reduce(0.0) { $0 + seconds($1) }
        let minSeconds = max(20.0, totalSeconds * 0.02)
        clusters.sort { seconds($0) > seconds($1) }
        var majors = Array(clusters.prefix(while: { seconds($0) >= minSeconds }).prefix(10))
        if majors.isEmpty, let first = clusters.first { majors = [first] }
        for minor in clusters.dropFirst(majors.count) {
            var best = 0, bestSim = -2.0
            for (i, m) in majors.enumerated() { let v = cosine(m.centroid, minor.centroid); if v > bestSim { bestSim = v; best = i } }
            majors[best].members += minor.members
        }
        Log.info("Speakers: \(clusters.count) raw clusters, \(majors.count) major voice(s) kept (min \(Int(minSeconds))s)")
        clusters = majors
        // Order by first appearance.
        clusters.sort { ($0.members.min() ?? 0) < ($1.members.min() ?? 0) }

        // Match every cluster first. When two clusters claim the same person, only the strongest match
        // is applied silently; a weaker duplicate is asked about, with the name offered as a guess.
        let matches = clusters.map { store.match($0.centroid, threshold: config.matchThreshold) }
        var bestForName: [String: Double] = [:]
        for m in matches { if let m { bestForName[m.name] = max(bestForName[m.name] ?? -1, m.score) } }
        var unknown: [UnknownSpeaker] = []
        var unknownIndex = 1
        for (ci, c) in clusters.enumerated() {
            let seconds = c.members.reduce(0.0) { $0 + segs[$1].end - segs[$1].start }
            var name: String
            let m = matches[ci]
            let confident = m.map { $0.score >= 0.75 || $0.score >= (bestForName[$0.name] ?? 0) } ?? false
            if let m, confident {
                name = m.name
                Log.info(String(format: "Speaker cluster %d matched %@ (%.2f, %.0fs)", ci, m.name, m.score, seconds))
            } else {
                name = "Speaker \(unknownIndex)"; unknownIndex += 1
                if let m { Log.info(String(format: "Speaker cluster %d weakly matched %@ (%.2f, %.0fs); asking", ci, m.name, m.score, seconds)) }
                // Plenty of candidates: whisper's longest segments often span a pause, and the panel
                // keeps only what is audible.
                let longest = c.members.sorted { segs[$0].end - segs[$0].start > segs[$1].end - segs[$1].start }.prefix(8)
                unknown.append(UnknownSpeaker(cluster: ci, label: name, centroid: c.centroid, seconds: seconds,
                                              samples: longest.map { (segs[$0].start, segs[$0].end) }, suggestion: m?.name))
            }
            for m in c.members { segs[m].speaker = name; segs[m].cluster = ci }
        }
        // Segments too short to embed take the speaker of the nearest neighbour in time.
        for i in segs.indices where segs[i].cluster == nil {
            var best: Int?
            var bestDist = Double.greatestFiniteMagnitude
            for j in segs.indices where segs[j].cluster != nil {
                let d = min(abs(segs[j].start - segs[i].end), abs(segs[i].start - segs[j].end))
                if d < bestDist { bestDist = d; best = j }
            }
            if let j = best { segs[i].speaker = segs[j].speaker; segs[i].cluster = segs[j].cluster } else { segs[i].speaker = unsplitName }
        }
        // Merge same-name clusters that matched the same person.
        return DiarizationResult(segments: segs, unknown: unknown)
    }

    /// Applies names chosen by the user and remembers their voices. Empty name keeps the placeholder.
    static func apply(names: [Int: String], to result: DiarizationResult, store: VoiceprintStore) -> [Segment] {
        var segs = result.segments
        for u in result.unknown {
            guard let raw = names[u.cluster]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { continue }
            for i in segs.indices where segs[i].cluster == u.cluster { segs[i].speaker = raw }
            store.add(name: raw, embedding: u.centroid)
        }
        return segs
    }
}
