import Foundation

/// Settings in ~/.config/parlez/config.json.
///
/// Every struct decodes key by key with a fallback to its default. The synthesised decoder throws on
/// the first missing key, which means adding one setting would make every config already on disk fail
/// to load and silently revert everything to defaults.
struct WatchedApp: Codable, Equatable {
    var name: String
    var bundleID: String
    var isBrowser: Bool = false

    init(name: String, bundleID: String, isBrowser: Bool = false) {
        self.name = name; self.bundleID = bundleID; self.isBrowser = isBrowser
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? "App"
        bundleID = (try? c.decode(String.self, forKey: .bundleID)) ?? ""
        isBrowser = (try? c.decode(Bool.self, forKey: .isBrowser)) ?? false
    }
}

struct WhisperConfig: Codable {
    var modelPath = "models/ggml-large-v3-turbo-q5_0.bin"
    var language = "auto"
    var multilingual = true
    var translateToEnglish = false
    /// Chunk length in seconds; 0 means sentence mode (one whisper call for the whole track).
    var chunkSeconds = 25.0
    var minSegmentDuration = 0.2
    /// 0 picks a sensible count for the machine.
    var threads = 0

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = WhisperConfig()
        modelPath = (try? c.decode(String.self, forKey: .modelPath)) ?? d.modelPath
        language = (try? c.decode(String.self, forKey: .language)) ?? d.language
        multilingual = (try? c.decode(Bool.self, forKey: .multilingual)) ?? d.multilingual
        translateToEnglish = (try? c.decode(Bool.self, forKey: .translateToEnglish)) ?? d.translateToEnglish
        chunkSeconds = (try? c.decode(Double.self, forKey: .chunkSeconds)) ?? d.chunkSeconds
        minSegmentDuration = (try? c.decode(Double.self, forKey: .minSegmentDuration)) ?? d.minSegmentDuration
        threads = (try? c.decode(Int.self, forKey: .threads)) ?? d.threads
    }
}

struct SummarizerConfig: Codable {
    /// "ollama", "command" or "none".
    var backend = "ollama"
    var enabled = true
    var model = "qwen3:8b"
    var endpoint = "http://127.0.0.1:11434"
    var allowThinking = false
    var timeoutSeconds = 600.0
    var chunkCharacters = 24_000
    /// Used when backend is "command". "{prompt}" is replaced by the prompt; otherwise it goes to stdin.
    var command: [String] = ["claude", "-p", "{prompt}"]
    /// Optional file overriding the built-in prompt.
    var promptPath = ""

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SummarizerConfig()
        backend = (try? c.decode(String.self, forKey: .backend)) ?? d.backend
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? d.enabled
        model = (try? c.decode(String.self, forKey: .model)) ?? d.model
        endpoint = (try? c.decode(String.self, forKey: .endpoint)) ?? d.endpoint
        allowThinking = (try? c.decode(Bool.self, forKey: .allowThinking)) ?? d.allowThinking
        timeoutSeconds = (try? c.decode(Double.self, forKey: .timeoutSeconds)) ?? d.timeoutSeconds
        chunkCharacters = (try? c.decode(Int.self, forKey: .chunkCharacters)) ?? d.chunkCharacters
        command = (try? c.decode([String].self, forKey: .command)) ?? d.command
        promptPath = (try? c.decode(String.self, forKey: .promptPath)) ?? d.promptPath
    }
}

struct SpeakersConfig: Codable {
    var enabled = true
    var yourName = "You"
    var matchThreshold = 0.65
    /// Command producing embeddings (see helpers/embed_speakers.py). Empty leaves the far side unsplit.
    var embedderCommand: [String] = []
    var askToName = true

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SpeakersConfig()
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? d.enabled
        yourName = (try? c.decode(String.self, forKey: .yourName)) ?? d.yourName
        matchThreshold = (try? c.decode(Double.self, forKey: .matchThreshold)) ?? d.matchThreshold
        embedderCommand = (try? c.decode([String].self, forKey: .embedderCommand)) ?? d.embedderCommand
        askToName = (try? c.decode(Bool.self, forKey: .askToName)) ?? d.askToName
    }
}

/// A transcript written while the call is on, for something else to follow. Off by default.
struct LiveConfig: Codable {
    var enabled = false
    /// How often the new audio is transcribed. Shorter is fresher and costs more GPU during the call.
    var intervalSeconds = 20.0
    /// Where `<session>.jsonl` and the `current` pointer go.
    var directory = "~/Documents/Parlez/Live"
    /// Empty uses whisper.modelPath. A smaller model here keeps the Mac responsive during the call.
    var modelPath = ""

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LiveConfig()
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? d.enabled
        intervalSeconds = (try? c.decode(Double.self, forKey: .intervalSeconds)) ?? d.intervalSeconds
        directory = (try? c.decode(String.self, forKey: .directory)) ?? d.directory
        modelPath = (try? c.decode(String.self, forKey: .modelPath)) ?? d.modelPath
    }
}

/// An Obsidian vault to file finished notes into. Off until meetingsDirectory is set.
struct VaultConfig: Codable {
    var enabled = false
    /// Where meeting notes live, e.g. "~/Documents/Notes/05 Meetings".
    var meetingsDirectory = ""
    /// Note titles here become the choices for the `project` field.
    var projectsDirectory = ""
    /// Note titles here are matched against speaker names for `attendees`.
    var contactsDirectory = ""
    /// Where the full transcript goes. Empty means "<meetingsDirectory>/Transcripts".
    var transcriptsDirectory = ""
    /// Show the panel to pick the note to merge into. Off picks the best candidate silently.
    var askBeforeFiling = true

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VaultConfig()
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? d.enabled
        meetingsDirectory = (try? c.decode(String.self, forKey: .meetingsDirectory)) ?? d.meetingsDirectory
        projectsDirectory = (try? c.decode(String.self, forKey: .projectsDirectory)) ?? d.projectsDirectory
        contactsDirectory = (try? c.decode(String.self, forKey: .contactsDirectory)) ?? d.contactsDirectory
        transcriptsDirectory = (try? c.decode(String.self, forKey: .transcriptsDirectory)) ?? d.transcriptsDirectory
        askBeforeFiling = (try? c.decode(Bool.self, forKey: .askBeforeFiling)) ?? d.askBeforeFiling
    }

    var isUsable: Bool { enabled && !meetingsDirectory.isEmpty }
    var meetingsURL: URL { URL(fileURLWithPath: meetingsDirectory.expandingTilde, isDirectory: true) }
    var projectsURL: URL? { projectsDirectory.isEmpty ? nil : URL(fileURLWithPath: projectsDirectory.expandingTilde, isDirectory: true) }
    var contactsURL: URL? { contactsDirectory.isEmpty ? nil : URL(fileURLWithPath: contactsDirectory.expandingTilde, isDirectory: true) }
    var transcriptsURL: URL {
        transcriptsDirectory.isEmpty ? meetingsURL.appendingPathComponent("Transcripts", isDirectory: true)
                                     : URL(fileURLWithPath: transcriptsDirectory.expandingTilde, isDirectory: true)
    }
}

struct Config: Codable {
    static let defaultWatchedApps: [WatchedApp] = [
        WatchedApp(name: "Microsoft Teams", bundleID: "com.microsoft.teams2"),
        WatchedApp(name: "Microsoft Teams (classic)", bundleID: "com.microsoft.teams"),
        WatchedApp(name: "Zoom", bundleID: "us.zoom.xos"),
        WatchedApp(name: "Webex", bundleID: "com.cisco.webexmeetingsapp"),
        WatchedApp(name: "Webex App", bundleID: "Cisco-Systems.Spark"),
        WatchedApp(name: "Slack", bundleID: "com.tinyspeck.slackmacgap"),
        WatchedApp(name: "Discord", bundleID: "com.hnc.Discord"),
        WatchedApp(name: "FaceTime", bundleID: "com.apple.FaceTime"),
        WatchedApp(name: "Skype", bundleID: "com.skype.skype"),
        WatchedApp(name: "Amazon Chime", bundleID: "com.amazon.Amazon-Chime"),
        WatchedApp(name: "Chrome", bundleID: "com.google.Chrome", isBrowser: true),
        WatchedApp(name: "Edge", bundleID: "com.microsoft.edgemac", isBrowser: true),
        WatchedApp(name: "Safari", bundleID: "com.apple.Safari", isBrowser: true),
        WatchedApp(name: "Arc", bundleID: "company.thebrowser.Browser", isBrowser: true),
    ]

    var watchedApps = Config.defaultWatchedApps
    var includeBrowsers = false
    var autoRecord = false
    var autoStopOnCallEnd = true
    var showOverlay = true
    var playSound = true
    var minimumCallSeconds = 45.0
    var debounceSeconds = 5.0
    /// How long the signals must be gone before a call counts as ended.
    var callEndSeconds = 12.0
    var autoDismissSeconds = 30.0
    var cooldownMinutes = 20.0
    var keepAudio = true
    var notesDirectory = "~/Documents/Parlez"
    var recordingsDirectory = "~/Documents/Parlez/Recordings"
    var ignoredInputDeviceSubstrings = ["BlackHole", "Loopback", "Soundflower", "Multi-Output", "VB-Cable", "Parlez"]
    var whisper = WhisperConfig()
    var summarizer = SummarizerConfig()
    var speakers = SpeakersConfig()
    var vault = VaultConfig()
    var live = LiveConfig()

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        watchedApps = (try? c.decode([WatchedApp].self, forKey: .watchedApps)) ?? d.watchedApps
        includeBrowsers = (try? c.decode(Bool.self, forKey: .includeBrowsers)) ?? d.includeBrowsers
        autoRecord = (try? c.decode(Bool.self, forKey: .autoRecord)) ?? d.autoRecord
        autoStopOnCallEnd = (try? c.decode(Bool.self, forKey: .autoStopOnCallEnd)) ?? d.autoStopOnCallEnd
        showOverlay = (try? c.decode(Bool.self, forKey: .showOverlay)) ?? d.showOverlay
        playSound = (try? c.decode(Bool.self, forKey: .playSound)) ?? d.playSound
        minimumCallSeconds = (try? c.decode(Double.self, forKey: .minimumCallSeconds)) ?? d.minimumCallSeconds
        debounceSeconds = (try? c.decode(Double.self, forKey: .debounceSeconds)) ?? d.debounceSeconds
        callEndSeconds = (try? c.decode(Double.self, forKey: .callEndSeconds)) ?? d.callEndSeconds
        autoDismissSeconds = (try? c.decode(Double.self, forKey: .autoDismissSeconds)) ?? d.autoDismissSeconds
        cooldownMinutes = (try? c.decode(Double.self, forKey: .cooldownMinutes)) ?? d.cooldownMinutes
        keepAudio = (try? c.decode(Bool.self, forKey: .keepAudio)) ?? d.keepAudio
        notesDirectory = (try? c.decode(String.self, forKey: .notesDirectory)) ?? d.notesDirectory
        recordingsDirectory = (try? c.decode(String.self, forKey: .recordingsDirectory)) ?? d.recordingsDirectory
        ignoredInputDeviceSubstrings = (try? c.decode([String].self, forKey: .ignoredInputDeviceSubstrings)) ?? d.ignoredInputDeviceSubstrings
        whisper = (try? c.decode(WhisperConfig.self, forKey: .whisper)) ?? d.whisper
        summarizer = (try? c.decode(SummarizerConfig.self, forKey: .summarizer)) ?? d.summarizer
        speakers = (try? c.decode(SpeakersConfig.self, forKey: .speakers)) ?? d.speakers
        vault = (try? c.decode(VaultConfig.self, forKey: .vault)) ?? d.vault
        live = (try? c.decode(LiveConfig.self, forKey: .live)) ?? d.live
    }

    // MARK: Paths

    static let fileURL = Log.directory.appendingPathComponent("config.json")

    var notesURL: URL { URL(fileURLWithPath: notesDirectory.expandingTilde, isDirectory: true) }
    var recordingsURL: URL { URL(fileURLWithPath: recordingsDirectory.expandingTilde, isDirectory: true) }

    /// Apps that count as meeting apps right now.
    var activeWatchedApps: [WatchedApp] {
        watchedApps.filter { includeBrowsers || !$0.isBrowser }
    }

    /// The checkout the app was built from. Written into the bundle at build time so an installed copy,
    /// launched at login with no useful working directory, can still find the model.
    static var rootDirectory: URL {
        if let p = Bundle.main.object(forInfoDictionaryKey: "ParlezRootPath") as? String, !p.isEmpty,
           FileManager.default.fileExists(atPath: p) {
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        if let p = ProcessInfo.processInfo.environment["PARLEZ_ROOT"], !p.isEmpty {
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        // Fallback for a bare executable in build/: the checkout is its parent.
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var dir = exe.deletingLastPathComponent()
        for _ in 0..<5 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("scripts/build.sh").path) { return dir }
            dir = dir.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    var resolvedModelPath: String {
        let p = whisper.modelPath.expandingTilde
        if p.hasPrefix("/") { return p }
        return Config.rootDirectory.appendingPathComponent(p).path
    }

    var resolvedLiveModelPath: String {
        let p = live.modelPath.expandingTilde
        if p.isEmpty { return resolvedModelPath }
        if p.hasPrefix("/") { return p }
        return Config.rootDirectory.appendingPathComponent(p).path
    }

    // MARK: Load / save

    static func load() -> Config {
        if let data = try? Data(contentsOf: fileURL) {
            do {
                let cfg = try JSONDecoder().decode(Config.self, from: data)
                // Rewrite so new keys appear in the file with their defaults.
                cfg.save()
                return cfg
            } catch {
                Log.error("Config failed to decode, using defaults: \(error)")
                return Config()
            }
        }
        let cfg = Config()
        cfg.save()
        Log.info("Created default config at \(fileURL.path)")
        return cfg
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) {
            try? data.write(to: Config.fileURL, options: .atomic)
        }
    }
}
