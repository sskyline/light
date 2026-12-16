import Foundation

public final class ClaudeDesktopLookup: @unchecked Sendable {
    private let appSupport: String
    private let lock = NSLock()
    private var cachedIndex: [String: String?]?
    private var expiresAt: Date = .distantPast

    public init(appSupport: String = (FileManager.default.homeDirectoryForCurrentUser.path as NSString).appendingPathComponent("Library/Application Support")) {
        self.appSupport = appSupport
    }

    public func findLocalSessionId(cliId: String, refresh: Bool = false) -> String? {
        guard Validation.isSessionUUID(cliId) else { return nil }
        let now = Date()
        lock.lock()
        let needRebuild = refresh || cachedIndex == nil || now >= expiresAt
        lock.unlock()

        let index: [String: String?]
        if needRebuild {
            let built = buildIndex()
            lock.lock()
            cachedIndex = built
            expiresAt = Date().addingTimeInterval(5)
            lock.unlock()
            index = built
        } else {
            lock.lock()
            index = cachedIndex ?? [:]
            lock.unlock()
        }
        return index[cliId.lowercased()] ?? nil
    }

    private func buildIndex() -> [String: String?] {
        let fm = FileManager.default
        var index: [String: String?] = [:]
        for profile in ["Claude", "Claude-3p"] {
            let root = ((appSupport as NSString).appendingPathComponent(profile) as NSString)
                .appendingPathComponent("claude-code-sessions")
            guard let accounts = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for account in accounts {
                let accountDir = (root as NSString).appendingPathComponent(account)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: accountDir, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let orgs = try? fm.contentsOfDirectory(atPath: accountDir) else { continue }
                for org in orgs {
                    let orgDir = (accountDir as NSString).appendingPathComponent(org)
                    var orgIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: orgDir, isDirectory: &orgIsDir), orgIsDir.boolValue else { continue }
                    guard let files = try? fm.contentsOfDirectory(atPath: orgDir) else { continue }
                    for file in files where file.hasSuffix(".json") {
                        let id = String(file.dropLast(5))
                        guard Validation.isClaudeDesktopId(id) else { continue }
                        let filePath = (orgDir as NSString).appendingPathComponent(file)
                        guard let data = fm.contents(atPath: filePath),
                              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              (record["sessionId"] as? String) == id,
                              (record["isArchived"] as? Bool) != true else {
                            continue
                        }
                        var cliIds: [String] = []
                        if let primary = record["cliSessionId"] as? String {
                            cliIds.append(primary)
                        }
                        if let previous = record["previousCliSessionIds"] as? [String] {
                            cliIds.append(contentsOf: previous)
                        }
                        for cliId in cliIds where Validation.isSessionUUID(cliId) {
                            let key = cliId.lowercased()
                            if let existing = index[key] {
                                if existing != id {
                                    index[key] = .some(nil)
                                }
                            } else {
                                index[key] = .some(id)
                            }
                        }
                    }
                }
            }
        }
        return index
    }
}
