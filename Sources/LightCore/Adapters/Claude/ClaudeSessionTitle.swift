import Foundation

extension SessionTitles {
    public static func readClaudeSessionTitle(
        sessionId: String,
        claudeHome: String = AgentConfigPaths.resolve().claudeDir
    ) -> String? {
        var reader = ClaudeTitleReader(home: claudeHome)
        return reader.read(ids: [sessionId])[sessionId]
    }
}

/// Directory enumeration is shared by a batch. An unchanged transcript, including a title miss,
/// never needs to be opened again while its result remains cached.
struct ClaudeTitleReader {
    let home: String
    private var cached: [String: (revision: FileRevision, title: String?)] = [:]
    private(set) var scans = 0

    init(home: String) { self.home = home }

    mutating func read(ids: [String]) -> [String: String] {
        let projectsDir = (home as NSString).appendingPathComponent("projects")
        guard !ids.isEmpty, let projects = try? FileManager.default.contentsOfDirectory(atPath: projectsDir) else { return [:] }
        var result: [String: String] = [:]
        for id in ids where Validation.isSessionUUID(id) {
            guard let transcript = findClaudeTranscript(projectsDir: projectsDir, projects: projects, sessionId: id),
                  let revision = FileRevision(path: transcript) else {
                cached.removeValue(forKey: id)
                continue
            }
            if cached[id]?.revision != revision {
                if cached.count >= 256, let oldest = cached.keys.first { cached.removeValue(forKey: oldest) }
                cached[id] = (revision, readTranscript(transcript, sessionId: id))
                scans += 1
            }
            result[id] = cached[id]?.title
        }
        return result
    }

    private func readTranscript(_ transcript: String, sessionId: String) -> String? {
        guard let file = fopen(transcript, "r") else { return nil }
        defer { fclose(file) }

        var customTitle = ""
        var autoTitle = ""
        var line: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(line) }
        while true {
            let length = getline(&line, &capacity, file)
            guard length > 0, let bytes = line else { break }
            guard strstr(bytes, "\"custom-title\"") != nil || strstr(bytes, "\"ai-title\"") != nil else { continue }
            let data = Data(bytes: bytes, count: length)
            guard let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sid = entry["sessionId"] as? String,
                  sid == sessionId else {
                continue
            }
            let type = entry["type"] as? String
            if type == "custom-title", let title = entry["customTitle"] as? String {
                customTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if type == "ai-title", let title = entry["aiTitle"] as? String {
                autoTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if !customTitle.isEmpty { return customTitle }
        if !autoTitle.isEmpty { return autoTitle }
        return nil
    }

    private func findClaudeTranscript(projectsDir: String, projects: [String], sessionId: String) -> String? {
        let fm = FileManager.default
        var latestPath: String?
        var latestDate = Date.distantPast
        for name in projects {
            let dirPath = (projectsDir as NSString).appendingPathComponent(name)
            let candidate = (dirPath as NSString).appendingPathComponent("\(sessionId).jsonl")
            guard let attrs = try? fm.attributesOfItem(atPath: candidate),
                  let type = attrs[.type] as? FileAttributeType,
                  type == .typeRegular else {
                continue
            }
            let mtime = (attrs[.modificationDate] as? Date) ?? Date.distantPast
            if latestPath == nil || mtime > latestDate {
                latestPath = candidate
                latestDate = mtime
            }
        }
        return latestPath
    }
}
