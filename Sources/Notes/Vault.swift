import Foundation

/// Files a summarised call into an Obsidian vault: merges it into a meeting note written by hand during
/// the call, or creates one in the vault's "Meeting Note" template shape, links the project and the
/// attendees' contact notes, and moves the full transcript next to it.
///
/// Frontmatter is handled as text, not YAML: the notes only ever use scalars and one-level lists, and
/// keeping unknown keys byte for byte matters more than parsing them.
final class Vault {
    let config: VaultConfig
    let summarizer: Summarizer
    let yourName: String

    init(config: VaultConfig, summarizer: Summarizer, yourName: String) {
        self.config = config; self.summarizer = summarizer; self.yourName = yourName
    }

    struct Candidate {
        var path: String
        var title: String
        /// Edited during the call, or filed from this session before.
        var suggested: Bool
    }

    /// What the panel (or the headless default) decides.
    struct Choice {
        /// Existing note to merge into; nil creates one.
        var existingPath: String?
        /// Project title to link; nil leaves whatever the note has, or asks the model.
        var project: String?
    }

    struct Request {
        var candidates: [Candidate]
        var newTitle: String
        var projects: [String]
        var attendees: [String]
        /// Project the model suggested, when the note has none.
        var suggestedProject: String?
    }

    // MARK: Lookup

    static func dayString(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: d)
    }

    /// The vault files meeting notes under "<meetings>/YYYY/MM/", by the meeting's day.
    func monthURL(for d: Date) -> URL {
        let day = Vault.dayString(d)
        return config.meetingsURL.appendingPathComponent(String(day.prefix(4)), isDirectory: true)
            .appendingPathComponent(String(day.dropFirst(5).prefix(2)), isDirectory: true)
    }

    private func titles(in dir: URL?) -> [String] {
        guard let dir, let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return items.filter { $0.pathExtension == "md" && !$0.lastPathComponent.hasPrefix("_") }
            .map { $0.deletingPathExtension().lastPathComponent }.sorted()
    }

    func projectTitles() -> [String] { titles(in: config.projectsURL) }
    func contactNames() -> [String] { titles(in: config.contactsURL) }

    /// Notes from the same day as the call, in its month folder or loose at the top. The one touched
    /// during the call, or the one this session was filed into before, comes marked.
    func candidates(for session: Session) -> [Candidate] {
        let day = Vault.dayString(session.startedAt)
        let end = session.endedAt ?? session.startedAt.addingTimeInterval(session.durationSeconds)
        let window = session.startedAt.addingTimeInterval(-15 * 60)...end.addingTimeInterval(30 * 60)
        let items = [monthURL(for: session.startedAt), config.meetingsURL].flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }
        var out: [Candidate] = []
        for url in items where url.pathExtension == "md" && url.lastPathComponent.hasPrefix(day) {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let touched = window.contains(modified)
            out.append(Candidate(path: url.path, title: url.deletingPathExtension().lastPathComponent, suggested: touched || url.path == session.vaultNotePath))
        }
        out.sort { $0.title < $1.title }
        // At most one suggestion: the previous filing wins, then the most recently touched.
        if out.filter({ $0.suggested }).count > 1 {
            let best = out.firstIndex { $0.path == session.vaultNotePath }
                ?? out.indices.max { a, b in modified(out[a].path) < modified(out[b].path) }
            for i in out.indices { out[i].suggested = i == best }
        }
        return out
    }

    private func modified(_ path: String) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
    }

    /// Speakers worth listing: contacts become links, other named people stay plain, placeholders go.
    func attendees(from speakers: [String]) -> [String] {
        let contacts = contactNames()
        var out: [String] = []
        for s in speakers {
            let name = s.trimmingCharacters(in: .whitespaces)
            if name.isEmpty || name == yourName || name == Diarizer.unsplitName { continue }
            if name.range(of: "^Speaker \\d+$", options: .regularExpression) != nil { continue }
            let link = Vault.matchContact(name, in: contacts).map { "[[\($0)]]" } ?? name
            if !out.contains(link) { out.append(link) }
        }
        return out
    }

    /// Case- and accent-insensitive; "Real Desfosses" finds "Réal Desfossés". A single first name
    /// matches only when exactly one contact has it.
    static func matchContact(_ name: String, in contacts: [String]) -> String? {
        let key = fold(name)
        if let exact = contacts.first(where: { fold($0) == key }) { return exact }
        let firsts = contacts.filter { fold($0).split(separator: " ").first.map(String.init) == key }
        return firsts.count == 1 ? firsts[0] : nil
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// The new note's name, in the template's "YYYY-MM-DD - Topic" form.
    func newTitle(for session: Session) -> String {
        var topic = (session.title ?? session.appName)
            .replacingOccurrences(of: "[*\"\\\\/<>:|?]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if topic.count > 80 { topic = String(topic.prefix(80)).trimmingCharacters(in: .whitespaces) }
        return "\(Vault.dayString(session.startedAt)) - \(topic)"
    }

    func request(for session: Session) -> Request {
        let candidates = candidates(for: session)
        let projects = projectTitles()
        let attendees = attendees(from: session.speakers)
        var suggested: String?
        let current = candidates.first { $0.suggested }.flatMap { try? String(contentsOfFile: $0.path, encoding: .utf8) }.map { Note.parse($0) }
        if current?.links(in: "project").isEmpty ?? true, let summary = session.summary {
            suggested = pickProject(summary: summary, title: session.title ?? "", attendees: attendees, projects: projects)
        }
        return Request(candidates: candidates, newTitle: newTitle(for: session), projects: projects, attendees: attendees, suggestedProject: suggested)
    }

    /// Picks the default without a panel.
    static func defaultChoice(_ r: Request) -> Choice {
        Choice(existingPath: r.candidates.first { $0.suggested }?.path, project: r.suggestedProject)
    }

    // MARK: Filing

    /// Writes the meeting note and moves the transcript. Returns the meeting note's path.
    @discardableResult
    func file(session: Session, choice: Choice) throws -> String {
        guard let summary = session.summary, !summary.isEmpty else {
            throw NSError(domain: "Parley", code: 40, userInfo: [NSLocalizedDescriptionKey: "No summary to file"])
        }
        let fm = FileManager.default
        let month = monthURL(for: session.startedAt)
        try fm.createDirectory(at: month, withIntermediateDirectories: true)

        var note: Note
        let target: URL
        if let path = choice.existingPath, let text = try? String(contentsOfFile: path, encoding: .utf8) {
            note = Note.parse(text)
            target = URL(fileURLWithPath: path)
        } else {
            note = Note.fresh(date: Vault.dayString(session.startedAt))
            target = Vault.freePath(in: month, title: newTitle(for: session))
        }

        // Frontmatter: project (chosen > existing), attendees (existing ∪ speakers), transcript link.
        if let p = choice.project, !p.isEmpty { note.setList("project", ["[[\(p)]]"]) }
        else if note.links(in: "project").isEmpty { note.setList("project", []) }
        var people = note.list("attendees")
        for a in attendees(from: session.speakers) where !people.contains(a) { people.append(a) }
        note.setList("attendees", people)
        if note.list("tags").isEmpty { note.setList("tags", ["meeting"]) }
        if note.scalar("type") == nil { note.setScalar("type", "meeting") }
        if note.scalar("date") == nil { note.setScalar("date", Vault.dayString(session.startedAt)) }

        // Two recordings can land in one note (a call that dropped and resumed), so transcripts accumulate.
        let transcriptTitle = try moveTranscript(session: session)
        var transcripts = note.list("transcript")
        if !transcripts.contains("[[\(transcriptTitle)]]") { transcripts.append("[[\(transcriptTitle)]]") }
        note.setList("transcript", transcripts)
        note.ensureHeaderBullet("Attendees", "`= this.attendees`")
        note.ensureHeaderBullet("Transcript", "`= this.transcript`")

        // Body: merge with the model, mechanical append if it misbehaves.
        let existing = Sections(discussion: note.section("Discussion"), decisions: note.section("Decisions"), actions: note.section("Action items"))
        let incoming = Sections(discussion: Summarizer.bullets(in: summary, section: "Key points").map { "- " + $0 },
                                decisions: Summarizer.bullets(in: summary, section: "Decisions").map { "- " + $0 },
                                actions: Summarizer.bullets(in: summary, section: "Actions").map {
                                    "- [ ] " + $0.replacingOccurrences(of: "^\\[[ xX]?\\]\\s*", with: "", options: .regularExpression) })
        var merged = mergeWithModel(existing: existing, incoming: incoming) ?? Sections.append(existing, incoming)
        merged.actions = merged.actions.map { Vault.linkOwner($0, contacts: contactNames()) }
        note.setSection("Discussion", merged.discussion)
        note.setSection("Decisions", merged.decisions)
        note.setSection("Action items", merged.actions)

        try note.render().write(to: target, atomically: true, encoding: .utf8)
        session.vaultNotePath = target.path
        session.save()
        Log.info("Filed \(session.id) into \(target.lastPathComponent)")
        return target.path
    }

    /// Moves Parley's own note (summary plus full transcript) into the vault; returns its title.
    private func moveTranscript(session: Session) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: config.transcriptsURL, withIntermediateDirectories: true)
        guard let source = session.notePath, fm.fileExists(atPath: source) else {
            throw NSError(domain: "Parley", code: 41, userInfo: [NSLocalizedDescriptionKey: "Transcript note missing at \(session.notePath ?? "?")"])
        }
        let base = URL(fileURLWithPath: source).deletingPathExtension().lastPathComponent
        let title = base.hasSuffix(" transcript") ? base : base + " transcript"
        let dest = config.transcriptsURL.appendingPathComponent(title + ".md")
        if dest.path != source {
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(atPath: source, toPath: dest.path)
            session.notePath = dest.path
        }
        return title
    }

    static func freePath(in dir: URL, title: String) -> URL {
        var url = dir.appendingPathComponent(title + ".md")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) { url = dir.appendingPathComponent("\(title)-\(n).md"); n += 1 }
        return url
    }

    /// "- [ ] Réal — do X" becomes "- [ ] [[Réal Desfossés]] — do X" when the owner is a contact.
    /// Any dash between owner and action; older summaries used "–" and "-".
    static let ownerPattern = try! NSRegularExpression(pattern: "^(\\s*- \\[[ x]\\] )([^—–\\[]{2,60}?)( [—–-] )")

    static func linkOwner(_ line: String, contacts: [String]) -> String {
        let ns = line as NSString
        guard let r = ownerPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return line }
        let owner = ns.substring(with: r.range(at: 2)).trimmingCharacters(in: .whitespaces)
        guard let c = matchContact(owner, in: contacts) else { return line }
        return ns.substring(with: r.range(at: 1)) + "[[\(c)]]" + ns.substring(with: r.range(at: 3)) + ns.substring(from: r.range.location + r.range.length)
    }

    // MARK: Model passes

    private func pickProject(summary: String, title: String, attendees: [String], projects: [String]) -> String? {
        guard !projects.isEmpty, summarizer.isEnabled else { return nil }
        let prompt = """
        Which one of these projects is the meeting below about? Answer with the project title exactly as written, on one line and nothing else. Answer NONE if no project clearly fits.

        Projects:
        \(projects.map { "- " + $0 }.joined(separator: "\n"))

        Meeting title: \(title)
        Attendees: \(attendees.joined(separator: ", "))

        \(summary)
        """
        guard let raw = try? summarizer.complete(prompt) else { return nil }
        let answer = Summarizer.cleanup(raw).body.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }?.replacingOccurrences(of: "^[-*\\s\"'\\[]+|[\"'\\]\\s.]+$", with: "", options: .regularExpression) ?? ""
        guard answer.uppercased() != "NONE" else { return nil }
        let hit = projects.first { Vault.fold($0) == Vault.fold(answer) }
        Log.info("Vault: project pick '\(answer)' -> \(hit ?? "no match")")
        return hit
    }

    struct Sections {
        var discussion: [String], decisions: [String], actions: [String]

        /// Incoming bullets go after what is there, skipping any already present (a re-run files twice).
        static func append(_ a: Sections, _ b: Sections) -> Sections {
            func join(_ x: [String], _ y: [String]) -> [String] {
                let kept = x.filter { $0.trimmingCharacters(in: .whitespaces) != "- [ ]" && $0.trimmingCharacters(in: .whitespaces) != "-" }
                let have = Set(kept.map(Vault.lineKey))
                let fresh = y.filter { !have.contains(Vault.lineKey($0)) }
                if kept.isEmpty { return fresh }
                if fresh.isEmpty { return kept }
                return kept + (kept.last?.isEmpty == true ? [] : [""]) + fresh
            }
            return Sections(discussion: join(a.discussion, b.discussion), decisions: join(a.decisions, b.decisions), actions: join(a.actions, b.actions))
        }
    }

    /// A line without its bullet, checkbox, heading marks, case, accents or spacing, for comparisons.
    static func lineKey(_ line: String) -> String {
        fold(line.replacingOccurrences(of: "^\\s*(?:[-*]\\s*|#+\\s*)*(?:\\[[ xX]?\\]\\s*)*", with: "", options: .regularExpression))
            .trimmingCharacters(in: CharacterSet(charactersIn: " .;:"))
    }

    /// The model only says which generated bullets the hand-written notes already cover; the note is
    /// then assembled mechanically, so nothing typed by hand is reworded and nothing is invented.
    private func mergeWithModel(existing: Sections, incoming: Sections) -> Sections? {
        guard summarizer.isEnabled else { return nil }
        let hand = (existing.discussion + existing.decisions + existing.actions)
            .filter { let t = $0.trimmingCharacters(in: .whitespaces); return !t.isEmpty && t != "- [ ]" && t != "-" }
        guard !hand.isEmpty else { return nil }   // nothing to compare against
        let generated = incoming.discussion + incoming.decisions + incoming.actions
        guard !generated.isEmpty else { return nil }
        let prompt = """
        Below are notes typed by hand during a meeting, then bullets generated from its transcript, numbered. Which generated bullets say nothing beyond what the hand-written notes already say? Reply with their numbers only, comma separated, on one line. Reply NONE if every generated bullet adds something. A bullet that adds a name, number, date or detail missing from the hand-written notes is not covered.

        HAND-WRITTEN:
        \(hand.joined(separator: "\n"))

        GENERATED:
        \(generated.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
        """
        guard let raw = try? summarizer.complete(prompt) else { return nil }
        let answer = Summarizer.cleanup(raw).body
        let covered = Set(answer.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }.filter { $0 >= 1 && $0 <= generated.count })
        if answer.uppercased().contains("NONE") && covered.isEmpty { return Sections.append(existing, incoming) }
        guard covered.count < generated.count else { Log.warn("Vault: model called every generated bullet a duplicate; appending all instead"); return nil }
        Log.info("Vault: \(covered.count) of \(generated.count) generated bullets already covered by hand notes")
        var i = 0
        func keep(_ lines: [String]) -> [String] { lines.filter { _ in i += 1; return !covered.contains(i) } }
        let kept = Sections(discussion: keep(incoming.discussion), decisions: keep(incoming.decisions), actions: keep(incoming.actions))
        return Sections.append(existing, kept)
    }
}

// MARK: - Note text

/// A vault note as frontmatter lines, header lines (before the first "## "), and "## " sections.
struct Note {
    var frontmatter: [String]
    var header: [String]
    var sections: [(name: String, lines: [String])]

    static func parse(_ text: String) -> Note {
        var lines = text.components(separatedBy: "\n")
        var fm: [String] = []
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---", let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            fm = Array(lines[1..<end]); lines = Array(lines[(end + 1)...])
        }
        var header: [String] = [], sections: [(String, [String])] = []
        var current: String?
        var buf: [String] = []
        func flush() { if let c = current { sections.append((c, buf)) } else { header = buf }; buf = [] }
        for l in lines {
            if l.hasPrefix("## ") { flush(); current = String(l.dropFirst(3)).trimmingCharacters(in: .whitespaces); continue }
            buf.append(l)
        }
        flush()
        return Note(frontmatter: fm, header: header, sections: sections.map { (name: $0.0, lines: $0.1) })
    }

    /// The template's shape, without the Templater bits.
    static func fresh(date: String) -> Note {
        Note(frontmatter: ["type: meeting", "date: \(date)", "project:", "attendees: []", "tags:", "  - meeting"],
             header: ["- **Date:** `= this.date`", "- **Project:** `= this.project`", "- **Attendees:** `= this.attendees`", ""],
             sections: [(name: "Discussion", lines: [""]), (name: "Decisions", lines: [""]), (name: "Action items", lines: ["", "- [ ]", ""])])
    }

    func render() -> String {
        var out = "---\n" + frontmatter.joined(separator: "\n") + "\n---\n"
        out += header.joined(separator: "\n")
        if !out.hasSuffix("\n") { out += "\n" }
        for s in sections {
            if !out.hasSuffix("\n\n") { out += "\n" }
            out += "## \(s.name)\n" + s.lines.joined(separator: "\n")
            if !out.hasSuffix("\n") { out += "\n" }
        }
        return out.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
    }

    // Sections

    func section(_ name: String) -> [String] {
        guard let s = sections.first(where: { $0.name.lowercased() == name.lowercased() }) else { return [] }
        var l = s.lines
        while l.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { l.removeFirst() }
        while l.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { l.removeLast() }
        return l
    }

    mutating func setSection(_ name: String, _ lines: [String]) {
        let body = [""] + lines + [""]
        if let i = sections.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) { sections[i].lines = body }
        else { sections.append((name: name, lines: body)) }
    }

    // Header bullets like "- **Attendees:** `= this.attendees`"

    mutating func ensureHeaderBullet(_ label: String, _ value: String) {
        let prefix = "- **\(label):**"
        if let i = header.firstIndex(where: { $0.hasPrefix(prefix) }) {
            if header[i].trimmingCharacters(in: .whitespaces) == prefix { header[i] = "\(prefix) \(value)" }
            return
        }
        let at = header.lastIndex { $0.hasPrefix("- **") }.map { $0 + 1 } ?? 0
        header.insert("\(prefix) \(value)", at: at)
    }

    // Frontmatter

    private func keyRange(_ key: String) -> Range<Int>? {
        guard let start = frontmatter.firstIndex(where: { $0.hasPrefix(key + ":") }) else { return nil }
        var end = start + 1
        while end < frontmatter.count, frontmatter[end].hasPrefix(" ") || frontmatter[end].hasPrefix("\t") || frontmatter[end].hasPrefix("- ") { end += 1 }
        return start..<end
    }

    func scalar(_ key: String) -> String? {
        guard let r = keyRange(key) else { return nil }
        let v = String(frontmatter[r.lowerBound].dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
        return v
    }

    /// Items of a list key, or the scalar as a one-item list. Quotes stripped.
    func list(_ key: String) -> [String] {
        guard let r = keyRange(key) else { return [] }
        let first = String(frontmatter[r.lowerBound].dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
        var items: [String] = []
        if first.hasPrefix("[") {
            items = first.dropFirst().dropLast().split(separator: ",").map { String($0) }
        } else if !first.isEmpty {
            items = [first]
        }
        for l in frontmatter[(r.lowerBound + 1)..<r.upperBound] {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("- ") { items.append(String(t.dropFirst(2))) }
        }
        return items.map { Note.unquote($0) }.filter { !$0.isEmpty }
    }

    /// The [[targets]] inside a key's values.
    func links(in key: String) -> [String] {
        list(key).compactMap { v in
            guard let a = v.range(of: "[["), let b = v.range(of: "]]", range: a.upperBound..<v.endIndex) else { return nil }
            return String(v[a.upperBound..<b.lowerBound])
        }
    }

    mutating func setScalar(_ key: String, _ value: String) {
        let line = "\(key): \(value)"
        if let r = keyRange(key) { frontmatter.replaceSubrange(r, with: [line]) } else { frontmatter.append(line) }
    }

    /// Writes the key as a block list, quoting wikilinks the way Obsidian does; an empty list as `key: []`.
    mutating func setList(_ key: String, _ values: [String]) {
        let lines: [String] = values.isEmpty ? ["\(key): []"] : ["\(key):"] + values.map { "  - " + Note.quote($0) }
        if let r = keyRange(key) { frontmatter.replaceSubrange(r, with: lines) } else { frontmatter.append(contentsOf: lines) }
    }

    static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, (t.hasPrefix("\"") && t.hasSuffix("\"")) || (t.hasPrefix("'") && t.hasSuffix("'")) { return String(t.dropFirst().dropLast()) }
        return t
    }

    static func quote(_ s: String) -> String {
        let needs = s.contains("[[") || s.contains(":") || s.contains("#") || s.hasPrefix("- ")
        return needs ? "\"" + s.replacingOccurrences(of: "\"", with: "\\\"") + "\"" : s
    }
}
