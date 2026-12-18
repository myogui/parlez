import Foundation

/// Saved voices: name once, recognise in every later call. Stored in ~/.config/parlez/voiceprints.json.
struct Voiceprint: Codable {
    var name: String
    var embedding: [Double]
    var samples: Int
}

final class VoiceprintStore {
    static let url = Log.directory.appendingPathComponent("voiceprints.json")
    private(set) var prints: [Voiceprint]

    init() {
        if let d = try? Data(contentsOf: VoiceprintStore.url), let p = try? JSONDecoder().decode([Voiceprint].self, from: d) { prints = p }
        else { prints = [] }
    }

    func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        if let d = try? enc.encode(prints) { try? d.write(to: VoiceprintStore.url, options: .atomic) }
    }

    func match(_ embedding: [Double], threshold: Double) -> (name: String, score: Double)? {
        var best: (String, Double)?
        for p in prints {
            let s = cosine(p.embedding, embedding)
            if s >= threshold, s > (best?.1 ?? -1) { best = (p.name, s) }
        }
        return best.map { (name: $0.0, score: $0.1) }
    }

    /// Adds a sample to a person, averaging into the existing print.
    func add(name: String, embedding: [Double]) {
        if let i = prints.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            var p = prints[i]
            let w = Double(p.samples)
            p.embedding = normalised(zip(p.embedding, embedding).map { ($0 * w + $1) / (w + 1) })
            p.samples += 1
            prints[i] = p
        } else {
            prints.append(Voiceprint(name: name, embedding: normalised(embedding), samples: 1))
        }
        save()
    }

    var names: [String] { prints.map { $0.name }.sorted() }
}

func cosine(_ a: [Double], _ b: [Double]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return -1 }
    var dot = 0.0, na = 0.0, nb = 0.0
    for i in 0..<a.count { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
    guard na > 0, nb > 0 else { return -1 }
    return dot / (na.squareRoot() * nb.squareRoot())
}

func normalised(_ v: [Double]) -> [Double] {
    let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return n > 0 ? v.map { $0 / n } : v
}

/// Runs the embedding command. JSON in, JSON out:
///   stdin   {"wav": "/path/call.wav", "segments": [[0.0, 6.04], ...]}
///   stdout  {"embeddings": [[...], null, ...]}
enum Embedder {
    static func embed(command: [String], wav: String, segments: [(Double, Double)], timeout: Double = 600) throws -> [[Double]?] {
        guard let exe = command.first else { throw NSError(domain: "Parlez", code: 10, userInfo: [NSLocalizedDescriptionKey: "Empty embedder command"]) }
        let proc = Process()
        let path = exe.hasPrefix("/") || exe.hasPrefix("~") ? exe.expandingTilde : (resolve(exe) ?? exe)
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = command.dropFirst().map { $0.expandingTilde }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        proc.standardInput = stdin; proc.standardOutput = stdout; proc.standardError = stderr
        try proc.run()
        let payload: [String: Any] = ["wav": wav, "segments": segments.map { [$0.0, $0.1] }]
        stdin.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try stdin.fileHandleForWriting.close()
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { outData = stdout.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { errData = stderr.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        if group.wait(timeout: .now() + timeout) == .timedOut { proc.terminate(); throw NSError(domain: "Parlez", code: 11, userInfo: [NSLocalizedDescriptionKey: "Embedder timed out"]) }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "Parlez", code: 12, userInfo: [NSLocalizedDescriptionKey: "Embedder exited \(proc.terminationStatus): \(String(data: errData, encoding: .utf8) ?? "")"])
        }
        guard let json = try JSONSerialization.jsonObject(with: outData) as? [String: Any], let list = json["embeddings"] as? [Any] else {
            throw NSError(domain: "Parlez", code: 13, userInfo: [NSLocalizedDescriptionKey: "Embedder returned no embeddings"])
        }
        return list.map { ($0 as? [NSNumber])?.map { $0.doubleValue } }
    }

    static func resolve(_ name: String) -> String? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        for p in paths { let c = (p as NSString).appendingPathComponent(name); if FileManager.default.isExecutableFile(atPath: c) { return c } }
        return nil
    }
}
