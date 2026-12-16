import Foundation

/// Shared by requests on the metadata queue. The last record for an ID wins.
/// A replacement, truncation, in-place rename, or append invalidates the snapshot.
struct CodexTitleIndex {
    private var revision: FileRevision?
    private var titles: [String: String] = [:]
    private(set) var scans = 0

    mutating func read(home: String) -> [String: String] {
        let path = (home as NSString).appendingPathComponent("session_index.jsonl")
        guard let current = FileRevision(path: path) else {
            revision = nil
            titles.removeAll()
            return [:]
        }
        if current == revision { return titles }
        guard let file = fopen(path, "r") else { return [:] }
        var line: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(line); fclose(file) }
        var updated: [String: String] = [:]
        scans += 1
        while true {
            let count = getline(&line, &capacity, file)
            guard count > 0, let line else { break }
            guard let entry = try? JSONSerialization.jsonObject(with: Data(bytes: line, count: count)) as? [String: Any],
                  let id = entry["id"] as? String else { continue }
            let title = (entry["thread_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            updated[id.lowercased()] = title.flatMap { $0.isEmpty ? nil : Validation.truncate($0, max: 400) }
        }
        // A concurrent writer may have left a partial final record. Retry the next time.
        guard ferror(file) == 0, current == FileRevision(path: path) else { return updated }
        revision = current
        titles = updated
        return titles
    }
}
