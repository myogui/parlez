import Foundation

/// Builds the note. The transcript groups consecutive segments by speaker, capped at 60 seconds per
/// block so one voice talking for ten minutes still gets timestamps along the way.
enum MarkdownWriter {
    static let maxBlockSeconds = 60.0

    static func dateString(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: d)
    }

    static func fileStamp(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH-mm"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: d)
    }

    static func speakers(in segments: [Segment], yourName: String) -> [String] {
        var seen: [String] = []
        if segments.contains(where: { $0.track == "mic" }) { seen.append(yourName) }
        for s in segments where s.track != "mic" && !seen.contains(s.speaker) { seen.append(s.speaker) }
        return seen
    }

    static func note(session: Session, segments: [Segment], config: Config, summary: String?, summaryStatus: String? = nil) -> String {
        let title = session.title ?? "\(session.appName) call"
        var md = "# \(title)\n\n"
        md += "- Date: \(dateString(session.startedAt))\n"
        md += "- Duration: \(formatClock(session.durationSeconds))\n"
        md += "- Source: \(session.appName)\n"
        md += "- Speakers: \(speakers(in: segments, yourName: config.speakers.yourName).joined(separator: ", "))\n\n"
        md += "## Summary\n\n"
        if let summary, !summary.isEmpty { md += summary.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" }
        else { md += "_\(summaryStatus ?? "Summary pending")_\n\n" }
        md += "## Transcript\n\n"
        md += transcript(segments)
        return md
    }

    static func transcript(_ segments: [Segment]) -> String {
        let sorted = segments.sorted { $0.start < $1.start }
        var md = ""
        var blockSpeaker = "", blockStart = 0.0, blockText: [String] = []
        func flush() {
            guard !blockText.isEmpty else { return }
            md += "**\(blockSpeaker)** [\(formatClock(blockStart))]\n\(blockText.joined(separator: " "))\n\n"
            blockText = []
        }
        for s in sorted {
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if s.speaker != blockSpeaker || s.start - blockStart >= maxBlockSeconds {
                flush(); blockSpeaker = s.speaker; blockStart = s.start
            }
            blockText.append(text)
        }
        flush()
        return md
    }

    /// Transcript text handed to the summariser: compact speaker-tagged lines.
    static func plainTranscript(_ segments: [Segment]) -> String {
        let sorted = segments.sorted { $0.start < $1.start }
        var lines: [String] = []
        var speaker = "", buf: [String] = []
        for s in sorted {
            if s.speaker != speaker { if !buf.isEmpty { lines.append("\(speaker): \(buf.joined(separator: " "))") }; speaker = s.speaker; buf = [] }
            buf.append(s.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if !buf.isEmpty { lines.append("\(speaker): \(buf.joined(separator: " "))") }
        return lines.joined(separator: "\n")
    }

    /// A file name safe for the Finder, keeping the date prefix so notes sort by time.
    static func fileName(for session: Session) -> String {
        var title = session.title ?? session.appName
        title = title.replacingOccurrences(of: "[/:\\\\?%*|\"<>]", with: "-", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if title.count > 80 { title = String(title.prefix(80)).trimmingCharacters(in: .whitespaces) }
        if title.isEmpty { title = session.appName }
        return "\(fileStamp(session.startedAt)) \(title).md"
    }
}
