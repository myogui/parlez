import Foundation

/// Recordings made elsewhere (a phone, a voice memo): one audio file becomes the call track of a
/// session, so speaker identification splits the voices in the room. There is no mic track.
enum AudioImport {
    static let extensions: Set<String> = ["aac", "m4a", "mp3", "mp4", "wav", "caf", "aif", "aiff", "flac", "ogg", "opus", "amr", "3gp", "mov"]

    /// Folders in the recordings root holding an audio file and no session.json: dropped there by hand.
    static func pending(in root: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        return items.filter { dir in
            (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                && !FileManager.default.fileExists(atPath: dir.appendingPathComponent("session.json").path)
                && audioFile(in: dir) != nil
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Makes a session of a folder in place. A "yyyy-MM-dd HH-mm Name" folder name gives the start and
    /// the source; otherwise the file's creation date and name do.
    static func adopt(folder: URL) throws -> Session {
        guard let audio = audioFile(in: folder) else {
            throw NSError(domain: "Parley", code: 50, userInfo: [NSLocalizedDescriptionKey: "No audio file in \(folder.lastPathComponent)"])
        }
        let name = folder.lastPathComponent
        var started = creationDate(audio)
        var source = audio.deletingPathExtension().lastPathComponent
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH-mm"; f.locale = Locale(identifier: "en_US_POSIX")
        if name.count >= 16, let d = f.date(from: String(name.prefix(16))) {
            started = d
            let rest = String(name.dropFirst(16)).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { source = rest }
        }
        let session = Session(adopting: folder, appName: source, startedAt: started)
        try finish(session, from: audio)
        return session
    }

    /// Imports a file from anywhere into a new session folder; the original stays where it is.
    static func importFile(_ audio: URL, into root: URL) throws -> Session {
        let session = Session(appName: audio.deletingPathExtension().lastPathComponent, bundleID: "", recordingsRoot: root, startedAt: creationDate(audio))
        try finish(session, from: audio)
        return session
    }

    private static func finish(_ session: Session, from audio: URL) throws {
        Log.info("Importing \(audio.path) into \(session.id)")
        try convert(audio, to: URL(fileURLWithPath: session.callPath))
        let seconds = WavReader.duration(of: session.callPath) ?? 0
        session.endedAt = session.startedAt.addingTimeInterval(seconds)
        session.state = .recorded
        session.save()
        Log.info(String(format: "Imported %@: %.0f s", session.id, seconds))
    }

    /// To a 16 kHz mono wav. ffmpeg first when installed: it reads through damaged packets that make
    /// Apple's decoder refuse the whole file (phone recorders write raw ADTS with a broken first frame).
    static func convert(_ src: URL, to dst: URL) throws {
        if let ffmpeg = Embedder.resolve("ffmpeg") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-nostdin", "-v", "error", "-i", src.path, "-vn", "-ac", "1", "-ar", "\(Int(kTargetSampleRate))", "-c:a", "pcm_s16le", "-y", dst.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            // A decode error on one packet makes the exit status non-zero while the rest converts fine.
            if (WavReader.duration(of: dst.path) ?? 0) > 1 { return }
            Log.warn("ffmpeg could not convert \(src.lastPathComponent) (status \(p.terminationStatus)); trying Core Audio")
        }
        do {
            try WavReader.write(try WavReader.read(src.path), to: dst)
        } catch {
            throw NSError(domain: "Parley", code: 51, userInfo: [NSLocalizedDescriptionKey:
                "Cannot read \(src.lastPathComponent): \(error.localizedDescription)\(Embedder.resolve("ffmpeg") == nil ? ". Installing ffmpeg (brew install ffmpeg) may help" : "")"])
        }
    }

    /// The largest audio file in the folder that is not one of Parley's own tracks.
    private static func audioFile(in dir: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.filter { extensions.contains($0.pathExtension.lowercased()) && !["mic.wav", "call.wav"].contains($0.lastPathComponent) }
            .max { ($0.fileSize ?? 0) < ($1.fileSize ?? 0) }
    }

    private static func creationDate(_ url: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.creationDate] as? Date) ?? Date()
    }
}

private extension URL {
    var fileSize: Int? { try? resourceValues(forKeys: [.fileSizeKey]).fileSize }
}
