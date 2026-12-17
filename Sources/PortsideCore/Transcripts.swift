import Foundation

// A container started with plain `docker run` carries no labels: nothing in
// Docker says which project it belongs to. The agent session that started it
// does — Claude Code's transcript holds the `docker run --name <name>` command
// and the directory it ran in, written moments before Docker created it.

/// Where the session that ran `docker run --name <name>` was working, read from
/// Claude Code's transcripts. Only sessions alive when the container was
/// created are searched — started before it, written to since — and only a
/// command logged within a minute of the creation counts, so a later mention
/// (a grep, a question about the container) never claims it.
func containerCreatorDirectory(name: String, created: Date) async -> String? {
    let root = NSHomeDirectory() + "/.claude/projects"
    let fm = FileManager.default
    var files: [String] = []
    for project in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
        let dir = root + "/" + project
        for file in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".jsonl") {
            let path = dir + "/" + file
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let modified = attrs[.modificationDate] as? Date,
                  let born = attrs[.creationDate] as? Date,
                  modified >= created.addingTimeInterval(-creatorWindow.before),
                  born <= created.addingTimeInterval(creatorWindow.after)
            else { continue }
            files.append(path)
        }
    }
    guard !files.isEmpty else { return nil }

    // fixed strings: grep skims gigabytes of transcripts at disk speed and
    // leaves the exact check to the few files that mention the name
    let matched = await Shell.run("/usr/bin/grep", ["-l", "-F", "-e", "--name \(name)", "-e", "--name=\(name)"] + files)
    var best: (dir: String, gap: TimeInterval)?
    for file in matched.split(whereSeparator: \.isNewline).map(String.init) {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8),
              let hit = creatorDirectory(transcript: text, name: name, created: created)
        else { continue }
        if best == nil || hit.gap < best!.gap { best = hit }
    }
    return best?.dir
}

/// Before: an agent's command is logged as it's issued, ahead of Docker's
/// timestamp. After: clocks and image pulls are not exact.
let creatorWindow = (before: TimeInterval(600), after: TimeInterval(60))

/// Whether `text` runs `docker run … --name NAME`, NAME whole: the next
/// character can't continue a Docker name ([A-Za-z0-9_.-]).
func runsContainer(_ text: Substring, named name: String) -> Bool {
    for flag in ["--name \(name)", "--name=\(name)"] {
        var from = text.startIndex
        while let hit = text.range(of: flag, range: from..<text.endIndex) {
            from = hit.upperBound
            let next = hit.upperBound < text.endIndex ? text[hit.upperBound] : " "
            guard !(next.isLetter || next.isNumber || "_.-".contains(next)) else { continue }
            let lookback = text.index(hit.lowerBound, offsetBy: -300, limitedBy: text.startIndex) ?? text.startIndex
            if text[lookback..<hit.lowerBound].contains("docker run") { return true }
        }
    }
    return false
}

/// The directory of the transcript entry that ran the command, and how far
/// from the container's creation it was logged. Nil when no entry falls inside
/// the window.
public func creatorDirectory(transcript: String, name: String, created: Date)
    -> (dir: String, gap: TimeInterval)? {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var best: (dir: String, gap: TimeInterval)?
    for line in transcript.split(whereSeparator: \.isNewline) where runsContainer(line, named: name) {
        guard let data = line.data(using: .utf8),
              let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cwd = entry["cwd"] as? String,
              let stamp = (entry["timestamp"] as? String).flatMap(iso.date(from:))
        else { continue }
        let offset = stamp.timeIntervalSince(created)
        guard offset >= -creatorWindow.before, offset <= creatorWindow.after else { continue }
        if best == nil || abs(offset) < best!.gap { best = (cwd, abs(offset)) }
    }
    return best
}
