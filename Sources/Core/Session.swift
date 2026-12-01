import Foundation

/// One transcript segment: what was said, by whom, when. Times are seconds from the call start.
struct Segment: Codable {
    var start: Double
    var end: Double
    var text: String
    /// "mic" or "call".
    var track: String
    var speaker: String
    var language: String?
    /// Cluster id on the call track, before a name is attached.
    var cluster: Int?
}

enum SessionState: String, Codable {
    case recording, recorded, transcribing, transcribed, identifying, writing, summarizing, done, failed, discarded
}

/// One call, on disk, resumable. session.json is rewritten after every state change so a crash mid
/// pipeline is recoverable. On the next launch anything not marked done is adopted; a session still
/// marked recording belongs to a process that is gone.
final class Session: Codable {
    var id: String
    var directory: String
    var appName: String
    var bundleID: String
    var startedAt: Date
    var endedAt: Date?
    var state: SessionState
    var micPath: String
    var callPath: String
    /// Seconds the call track starts after the mic track (positive) once both are padded to one clock.
    var callOffsetSeconds: Double = 0
    var micDeviceChanges = 0
    var callTapRebuilds = 0
    var callDroppedFrames = 0
    var notePath: String?
    /// The meeting note in the vault this session was filed into, so a re-run offers the same one.
    var vaultNotePath: String?
    /// Hidden from the Unfiled Notes window: the user decided this one stays out of the vault.
    var filingHidden = false
    var title: String?
    var summary: String?
    var speakers: [String] = []
    var error: String?

    enum CodingKeys: String, CodingKey {
        case id, directory, appName, bundleID, startedAt, endedAt, state, micPath, callPath, callOffsetSeconds
        case micDeviceChanges, callTapRebuilds, callDroppedFrames, notePath, vaultNotePath, filingHidden, title, summary, speakers, error
    }

    init(appName: String, bundleID: String, recordingsRoot: URL, startedAt: Date = Date()) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        let stamp = f.string(from: startedAt)
        var dir = recordingsRoot.appendingPathComponent("\(stamp) \(appName)", isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: dir.path) {
            dir = recordingsRoot.appendingPathComponent("\(stamp) \(appName) \(n)", isDirectory: true); n += 1
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.id = dir.lastPathComponent
        self.directory = dir.path
        self.appName = appName
        self.bundleID = bundleID
        self.startedAt = startedAt
        self.state = .recording
        self.micPath = dir.appendingPathComponent("mic.wav").path
        self.callPath = dir.appendingPathComponent("call.wav").path
    }

    /// A session in a folder that already exists, for an imported recording.
    init(adopting dir: URL, appName: String, startedAt: Date) {
        self.id = dir.lastPathComponent
        self.directory = dir.path
        self.appName = appName
        self.bundleID = ""
        self.startedAt = startedAt
        self.state = .recorded
        self.micPath = dir.appendingPathComponent("mic.wav").path
        self.callPath = dir.appendingPathComponent("call.wav").path
    }

    required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        directory = (try? c.decode(String.self, forKey: .directory)) ?? ""
        appName = (try? c.decode(String.self, forKey: .appName)) ?? "Call"
        bundleID = (try? c.decode(String.self, forKey: .bundleID)) ?? ""
        startedAt = (try? c.decode(Date.self, forKey: .startedAt)) ?? Date()
        endedAt = try? c.decode(Date.self, forKey: .endedAt)
        state = (try? c.decode(SessionState.self, forKey: .state)) ?? .recorded
        micPath = (try? c.decode(String.self, forKey: .micPath)) ?? (directory as NSString).appendingPathComponent("mic.wav")
        callPath = (try? c.decode(String.self, forKey: .callPath)) ?? (directory as NSString).appendingPathComponent("call.wav")
        callOffsetSeconds = (try? c.decode(Double.self, forKey: .callOffsetSeconds)) ?? 0
        micDeviceChanges = (try? c.decode(Int.self, forKey: .micDeviceChanges)) ?? 0
        callTapRebuilds = (try? c.decode(Int.self, forKey: .callTapRebuilds)) ?? 0
        callDroppedFrames = (try? c.decode(Int.self, forKey: .callDroppedFrames)) ?? 0
        notePath = try? c.decode(String.self, forKey: .notePath)
        vaultNotePath = try? c.decode(String.self, forKey: .vaultNotePath)
        filingHidden = (try? c.decode(Bool.self, forKey: .filingHidden)) ?? false
        title = try? c.decode(String.self, forKey: .title)
        summary = try? c.decode(String.self, forKey: .summary)
        speakers = (try? c.decode([String].self, forKey: .speakers)) ?? []
        error = try? c.decode(String.self, forKey: .error)
    }

    var directoryURL: URL { URL(fileURLWithPath: directory, isDirectory: true) }
    var fileURL: URL { directoryURL.appendingPathComponent("session.json") }
    var segmentsURL: URL { directoryURL.appendingPathComponent("segments.json") }

    var durationSeconds: Double {
        if let e = endedAt { return e.timeIntervalSince(startedAt) }
        return WavReader.duration(of: micPath) ?? Date().timeIntervalSince(startedAt)
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(self) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func set(_ s: SessionState) {
        state = s
        save()
        Log.info("Session \(id): \(s.rawValue)")
    }

    func saveSegments(_ segments: [Segment]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(segments) { try? data.write(to: segmentsURL, options: .atomic) }
    }

    func loadSegments() -> [Segment]? {
        guard let data = try? Data(contentsOf: segmentsURL) else { return nil }
        return try? JSONDecoder().decode([Segment].self, from: data)
    }

    static func load(directory: URL) -> Session? {
        let url = directory.appendingPathComponent("session.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let s = try? dec.decode(Session.self, from: data) else { return nil }
        // The folder may have been moved; trust where we found it.
        if s.directory != directory.path {
            s.directory = directory.path
            s.micPath = directory.appendingPathComponent("mic.wav").path
            s.callPath = directory.appendingPathComponent("call.wav").path
        }
        return s
    }

    /// Finished sessions whose summary never came (the summariser was down or off at the time).
    static func missingSummary(in root: URL) -> [Session] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return items.compactMap { Session.load(directory: $0) }
            .filter { $0.state == .done && ($0.summary ?? "").isEmpty && $0.loadSegments() != nil }
            .sorted { $0.startedAt < $1.startedAt }
    }

    /// Summarised sessions that never reached the vault (skipped, dismissed or failed), newest first.
    static func unfiled(in root: URL) -> [Session] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return items.compactMap { Session.load(directory: $0) }
            .filter { $0.state == .done && !($0.summary ?? "").isEmpty && $0.vaultNotePath == nil && !$0.filingHidden }
            .sorted { $0.startedAt > $1.startedAt }
    }

    /// Sessions on disk that did not reach a terminal state.
    static func unfinished(in root: URL) -> [Session] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return items.compactMap { Session.load(directory: $0) }
            .filter { ![.done, .failed, .discarded].contains($0.state) }
            .sorted { $0.startedAt < $1.startedAt }
    }
}
