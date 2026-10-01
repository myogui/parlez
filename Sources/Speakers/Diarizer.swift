import Foundation

/// A far-end voice the store does not know yet. Offered to the user for naming after the call.
struct UnknownSpeaker {
    var cluster: Int
    var label: String
    var centroid: [Double]
    var seconds: Double
    /// A few (start, end) ranges on the call track to play as a sample.
    var samples: [(Double, Double)]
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

        // Agglomerative clustering on centroids: merge the most similar pair while it clears the threshold.
        var clusters: [(members: [Int], centroid: [Double])] = []
        for (i, e) in embeddings.enumerated() { if let e { clusters.append(([i], normalised(e))) } }
        let threshold = max(0.5, config.matchThreshold)
        while clusters.count > 1 {
            var best = (-1.0, 0, 0)
            for a in 0..<clusters.count { for b in (a + 1)..<clusters.count {
                let s = cosine(clusters[a].centroid, clusters[b].centroid)
                if s > best.0 { best = (s, a, b) }
            } }
            guard best.0 >= threshold else { break }
            let (_, a, b) = best
            let members = clusters[a].members + clusters[b].members
            let wa = Double(clusters[a].members.count), wb = Double(clusters[b].members.count)
            let centroid = normalised(zip(clusters[a].centroid, clusters[b].centroid).map { ($0 * wa + $1 * wb) / (wa + wb) })
            clusters.remove(at: b); clusters[a] = (members, centroid)
        }
        // Order clusters by first appearance.
        clusters.sort { ($0.members.min() ?? 0) < ($1.members.min() ?? 0) }

        var unknown: [UnknownSpeaker] = []
        var unknownIndex = 1
        for (ci, c) in clusters.enumerated() {
            let seconds = c.members.reduce(0.0) { $0 + segs[$1].end - segs[$1].start }
            var name: String
            if let m = store.match(c.centroid, threshold: config.matchThreshold) {
                name = m.name
                Log.info(String(format: "Speaker cluster %d matched %@ (%.2f, %.0fs)", ci, m.name, m.score, seconds))
            } else {
                name = "Speaker \(unknownIndex)"; unknownIndex += 1
                let longest = c.members.sorted { segs[$0].end - segs[$0].start > segs[$1].end - segs[$1].start }.prefix(3)
                unknown.append(UnknownSpeaker(cluster: ci, label: name, centroid: c.centroid, seconds: seconds,
                                              samples: longest.map { (segs[$0].start, segs[$0].end) }))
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
