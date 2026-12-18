import Foundation

/// Summaries via ollama or an arbitrary command. Runs after the note is written, so a slow or dead model
/// never costs the transcript.
final class Summarizer {
    let config: SummarizerConfig
    init(config: SummarizerConfig) { self.config = config }

    struct Result { var title: String?; var body: String }

    var isEnabled: Bool { config.enabled && config.backend != "none" }

    /// Why the backend cannot answer right now, with what to do about it, or nil when it can. Cheap enough
    /// to run at launch and when a recording starts, so the user hears about a dead ollama while there is
    /// still time to fix it, instead of finding a note with no summary after the call.
    func problem() -> String? {
        guard isEnabled else { return nil }
        switch config.backend {
        case "ollama": return ollamaProblem()
        case "command":
            guard let exe = config.command.first, !exe.isEmpty else { return "Summariser command is empty in config.json" }
            let path = exe.hasPrefix("/") ? exe : Embedder.resolve(exe)
            return path.map { FileManager.default.isExecutableFile(atPath: $0) } == true ? nil
                : "Summariser command '\(exe)' not found. Install it or fix summarizer.command in config.json"
        default: return nil
        }
    }

    private func ollamaProblem() -> String? {
        let url = URL(string: config.endpoint)!.appendingPathComponent("api/tags")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3; cfg.timeoutIntervalForResource = 3
        let sem = DispatchSemaphore(value: 0)
        var data: Data?, failed = false
        URLSession(configuration: cfg).dataTask(with: url) { d, _, e in data = d; failed = e != nil; sem.signal() }.resume()
        if sem.wait(timeout: .now() + 4) == .timedOut || failed || data == nil {
            return "ollama is not running at \(config.endpoint). Start it with 'brew services start ollama' (or 'ollama serve')"
        }
        guard let json = try? JSONSerialization.jsonObject(with: data!) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return nil }   // reachable but odd; let the real call decide
        let names = models.compactMap { $0["name"] as? String }
        let wanted = config.model.contains(":") ? config.model : config.model + ":latest"
        if names.isEmpty || names.contains(wanted) || names.contains(config.model) { return nil }
        return "ollama has no model '\(config.model)'. Run 'ollama pull \(config.model)' or change summarizer.model in config.json"
    }

    static let builtInPrompt = """
    You are writing meeting notes from a transcript. Speaker names are given before each colon.
    Reply in the language the meeting was mostly held in. Output Markdown only, in exactly this shape, with no preamble and no commentary:

    # <a specific one-line title for this meeting, at most ten words, describing its actual subject>

    ### Decisions
    - one bullet per decision: anything the participants agreed on, settled or chose during the meeting, including choices of approach, scope, format, dates and who does what. A sentence like "we agreed to", "let's go with", "on part sur" or "on fait comme ça" marks a decision. Write "- None recorded" only if nothing at all was settled.

    ### Actions
    - [ ] Owner — the action, concrete and short. The owner is a person's name. "Them" is a placeholder for unidentified participants, not a name: use the real name when the conversation makes it clear who it is, otherwise omit the owner and the dash.

    ### Key points
    - 3 to 8 bullets covering what was discussed, including numbers, dates and names mentioned

    Do not invent content that is not in the transcript. Do not add sections. Do not repeat these instructions.
    Write everything in one language, the one the meeting was mostly held in.

    Transcript:
    """

    func prompt() -> String {
        if !config.promptPath.isEmpty, let s = try? String(contentsOfFile: config.promptPath.expandingTilde, encoding: .utf8) { return s }
        return Summarizer.builtInPrompt
    }

    func summarize(transcript: String, meta: String) throws -> Result {
        let header = "Meeting: \(meta)\n\n"
        if transcript.count <= config.chunkCharacters {
            let raw = try run(prompt() + "\n" + header + transcript)
            return Summarizer.cleanup(raw)
        }
        // Long transcript: summarise chunks, then merge.
        let chunks = Summarizer.split(transcript, size: config.chunkCharacters)
        Log.info("Summarizer: \(transcript.count) chars in \(chunks.count) chunks")
        var partials: [String] = []
        for (i, c) in chunks.enumerated() {
            let p = prompt() + "\nThis is part \(i + 1) of \(chunks.count) of the transcript.\n\n" + header + c
            partials.append(Summarizer.cleanup(try run(p)).body)
        }
        let merge = """
        Below are partial notes from consecutive parts of one meeting. Merge them into one set of notes in exactly this shape, no preamble:

        # <a specific one-line title for the whole meeting, at most ten words>

        ### Decisions
        - ...
        ### Actions
        - [ ] Owner — action
        ### Key points
        - ...

        Remove duplicates. Keep every distinct decision and action that appears in any part; a decision listed in one part is a decision of the meeting. Anything the participants agreed on or settled counts as a decision, even if it was only mentioned under key points. Write everything in one language, the one most of the parts use; translate any bullet written in another language rather than copying it.

        """ + header + partials.enumerated().map { "Part \($0.offset + 1):\n\($0.element)" }.joined(separator: "\n\n")
        var merged = Summarizer.cleanup(try run(merge))
        // The merge step tends to drop decisions the parts found. Put them back, deduplicated.
        if Summarizer.bullets(in: merged.body, section: "Decisions").isEmpty {
            var seen = Set<String>(), union: [String] = []
            for p in partials { for b in Summarizer.bullets(in: p, section: "Decisions") {
                let k = TranscriptFilter.normalise(b); if !k.isEmpty, !seen.contains(k) { seen.insert(k); union.append(b) }
            } }
            if !union.isEmpty {
                merged.body = Summarizer.replaceSection(in: merged.body, section: "Decisions", bullets: Array(union.prefix(12)))
                Log.info("Summarizer: restored \(min(12, union.count)) decisions from the parts")
            }
        }
        return merged
    }

    /// Bullets under "### <section>", excluding "None recorded" placeholders.
    static func bullets(in body: String, section: String) -> [String] {
        var out: [String] = [], inside = false
        for line in body.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#") { inside = t.lowercased().hasSuffix(section.lowercased()); continue }
            guard inside, t.hasPrefix("- ") else { continue }
            let text = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if text.lowercased().hasPrefix("none") || text.lowercased().hasPrefix("aucune") { continue }
            out.append(text)
        }
        return out
    }

    static func replaceSection(in body: String, section: String, bullets: [String]) -> String {
        var out: [String] = [], inside = false, done = false
        for line in body.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#") {
                if inside { inside = false }
                out.append(line)
                if !done, t.lowercased().hasSuffix(section.lowercased()) { inside = true; done = true; out += bullets.map { "- " + $0 } }
                continue
            }
            if inside { continue }
            out.append(line)
        }
        if !done { out.append("### \(section)"); out += bullets.map { "- " + $0 } }
        return out.joined(separator: "\n")
    }

    // MARK: Backends

    /// One completion on the configured backend, for callers with their own prompt (the vault filer).
    func complete(_ prompt: String) throws -> String { try run(prompt) }

    private func run(_ prompt: String) throws -> String {
        switch config.backend {
        case "ollama": return try runOllama(prompt)
        case "command": return try runCommand(prompt)
        default: throw NSError(domain: "Parlez", code: 20, userInfo: [NSLocalizedDescriptionKey: "Summariser disabled"])
        }
    }

    private func runOllama(_ prompt: String) throws -> String {
        var text = prompt
        if !config.allowThinking { text += "\n/no_think" }
        var body: [String: Any] = [
            "model": config.model,
            "messages": [["role": "user", "content": text]],
            "stream": false,
            "options": ["temperature": 0.2, "num_ctx": 16384],
        ]
        if !config.allowThinking { body["think"] = false }
        var req = URLRequest(url: URL(string: config.endpoint)!.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = config.timeoutSeconds
        let sem = DispatchSemaphore(value: 0)
        var data: Data?, error: Error?, status = 0
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = config.timeoutSeconds
        cfg.timeoutIntervalForResource = config.timeoutSeconds
        let task = URLSession(configuration: cfg).dataTask(with: req) { d, r, e in
            data = d; error = e; status = (r as? HTTPURLResponse)?.statusCode ?? 0; sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + config.timeoutSeconds + 5) == .timedOut { task.cancel(); throw NSError(domain: "Parlez", code: 21, userInfo: [NSLocalizedDescriptionKey: "ollama timed out"]) }
        if let error { throw NSError(domain: "Parlez", code: 22, userInfo: [NSLocalizedDescriptionKey: "ollama unreachable at \(config.endpoint): \(error.localizedDescription)"]) }
        guard let data, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Parlez", code: 23, userInfo: [NSLocalizedDescriptionKey: "ollama returned no JSON (HTTP \(status))"])
        }
        if let err = json["error"] as? String { throw NSError(domain: "Parlez", code: 24, userInfo: [NSLocalizedDescriptionKey: "ollama: \(err)"]) }
        guard let msg = json["message"] as? [String: Any], let content = msg["content"] as? String else {
            throw NSError(domain: "Parlez", code: 25, userInfo: [NSLocalizedDescriptionKey: "ollama response had no message (HTTP \(status))"])
        }
        return content
    }

    private func runCommand(_ prompt: String) throws -> String {
        guard let exe = config.command.first else { throw NSError(domain: "Parlez", code: 26, userInfo: [NSLocalizedDescriptionKey: "Empty summariser command"]) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe.hasPrefix("/") ? exe : (Embedder.resolve(exe) ?? exe))
        let usesPlaceholder = config.command.contains { $0.contains("{prompt}") }
        proc.arguments = config.command.dropFirst().map { $0.replacingOccurrences(of: "{prompt}", with: prompt) }
        let stdin = Pipe(), stdout = Pipe()
        proc.standardInput = stdin; proc.standardOutput = stdout; proc.standardError = FileHandle.standardError
        try proc.run()
        if !usesPlaceholder { stdin.fileHandleForWriting.write(prompt.data(using: .utf8)!) }
        try stdin.fileHandleForWriting.close()
        var out = Data()
        let group = DispatchGroup(); group.enter()
        DispatchQueue.global().async { out = stdout.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        if group.wait(timeout: .now() + config.timeoutSeconds) == .timedOut { proc.terminate(); throw NSError(domain: "Parlez", code: 27, userInfo: [NSLocalizedDescriptionKey: "Summariser command timed out"]) }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw NSError(domain: "Parlez", code: 28, userInfo: [NSLocalizedDescriptionKey: "Summariser command exited \(proc.terminationStatus)"]) }
        return String(data: out, encoding: .utf8) ?? ""
    }

    // MARK: Cleanup

    static func split(_ text: String, size: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if current.count + line.count + 1 > size, !current.isEmpty { chunks.append(current); current = "" }
            current += line + "\n"
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { chunks.append(current) }
        return chunks
    }

    static let junkTitles = ["title", "meeting title", "one-line title", "a specific one-line title", "meeting notes", "untitled",
                             "a specific one-line title for this meeting", "a specific one-line title for the whole meeting"]

    /// Clean up after the model: thinking blocks, fences, broken checkboxes, phantom owners, copied examples.
    static func cleanup(_ raw: String) -> Result {
        var s = raw
        s = s.replacingOccurrences(of: "(?s)<think>.*?</think>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?s)<think>.*$", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?m)^```[a-zA-Z]*\\s*$", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\[\\s*\\n\\s*\\]", with: "[ ]", options: .regularExpression)   // a line break inside a checkbox
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)

        var title: String?
        var lines = s.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let first = lines[i].trimmingCharacters(in: .whitespaces)
            if first.hasPrefix("# ") || (first.hasPrefix("#") && !first.hasPrefix("##")) {
                var t = first.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                t = t.replacingOccurrences(of: "^[\"'<\\[]+|[\"'>\\]]+$", with: "", options: .regularExpression)
                t = t.replacingOccurrences(of: "^(Title|Meeting title)\\s*:\\s*", with: "", options: [.regularExpression, .caseInsensitive])
                t = t.replacingOccurrences(of: "\\*\\*", with: "")
                // The model likes to append the meeting date it was given.
                t = t.replacingOccurrences(of: "[,(\\s-]*\\(?\\d{4}-\\d{2}-\\d{2}( \\d{2}:\\d{2})?\\)?\\s*$", with: "", options: .regularExpression)
                if !t.isEmpty, t.count <= 120, !junkTitles.contains(t.lowercased()), !t.lowercased().contains("one-line title") { title = t }
                lines.remove(at: i)
            }
        }
        var out: [String] = []
        for var line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Section headings at one depth under "## Summary".
            if let m = trimmed.range(of: "^#{1,6}\\s+", options: .regularExpression) {
                let name = String(trimmed[m.upperBound...]).replacingOccurrences(of: "\\*\\*", with: "", options: .regularExpression)
                line = "### " + name
                out.append(line); continue
            }
            if trimmed.range(of: "^\\*\\*(Decisions|Actions|Key points|Action items|Next steps)\\*\\*:?$", options: [.regularExpression, .caseInsensitive]) != nil {
                out.append("### " + trimmed.replacingOccurrences(of: "[*:]", with: "", options: .regularExpression)); continue
            }
            // Checkboxes: "- [ Owner" or "- []" or "- [x" -> "- [ ] Owner".
            line = line.replacingOccurrences(of: "^(\\s*)[-*]\\s*\\[\\s*\\]\\s*", with: "$1- [ ] ", options: .regularExpression)
            line = line.replacingOccurrences(of: "^(\\s*)[-*]\\s*\\[\\s(?!\\])", with: "$1- [ ] ", options: .regularExpression)
            line = line.replacingOccurrences(of: "^(\\s*)[-*]\\s*\\[[xX]\\]\\s*", with: "$1- [x] ", options: .regularExpression)
            // Owners: "(Unassigned)" after a real owner, and "None —" where no owner exists.
            line = line.replacingOccurrences(of: "\\[\\[\\s*\\]", with: "[ ]", options: .regularExpression)
            line = line.replacingOccurrences(of: "^(\\s*)- \\[ \\](\\s*\\[\\s*\\])+\\s*", with: "$1- [ ] ", options: .regularExpression)
            if line.contains("- [ ]") {
                // One dash style between owner and action.
                line = line.replacingOccurrences(of: "^(\\s*- \\[ \\] [^—–:-]{2,60}?)\\s+[–-]\\s+", with: "$1 — ", options: .regularExpression)
                line = line.replacingOccurrences(of: "\\s*\\((Unassigned|unassigned|No owner|TBD)\\)", with: "", options: .regularExpression)
                line = line.replacingOccurrences(of: "- \\[ \\]\\s*(None|Unassigned|N/A|Nobody|No owner|TBD|Unknown)\\s*[—–-]+\\s*", with: "- [ ] ", options: .regularExpression)
                line = line.replacingOccurrences(of: "- \\[ \\]\\s*\\*\\*([^*]+)\\*\\*\\s*[—–:-]+\\s*", with: "- [ ] $1 — ", options: .regularExpression)
            }
            out.append(line)
        }
        var body = out.map { $0.replacingOccurrences(of: "[ \\t]+$", with: "", options: .regularExpression) }.joined(separator: "\n")
        body = body.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return Result(title: title, body: body)
    }
}
