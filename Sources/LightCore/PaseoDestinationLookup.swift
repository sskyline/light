import Foundation

public struct PaseoDestinationLookup: Sendable {
    private struct AgentRecord: Decodable {
        struct Persistence: Decodable {
            let provider: String
            let sessionId: String
        }

        let id: String
        let archivedAt: String?
        let persistence: Persistence?
    }

    private struct SessionKey: Hashable {
        let provider: String
        let sessionId: String
    }

    private enum Match {
        case unique(String)
        case ambiguous
    }

    private struct Index {
        let serverId: String?
        let matches: [SessionKey: Match]
    }

    private final class IndexCache: @unchecked Sendable {
        private let condition = NSCondition()
        private let ttl: TimeInterval
        private let scan: @Sendable () -> Index
        private let onWait: (@Sendable () -> Void)?
        private var cached: Index?
        private var expiresAt: Date = .distantPast
        private var inFlight = false
        private var inFlightForced = false
        private var forcedScanGen: UInt64 = 0
        private var completedForcedGen: UInt64 = 0
        private var completedAnyGen: UInt64 = 0
        private var completedBatchToken: UInt64 = 0

        init(ttl: TimeInterval, onWait: (@Sendable () -> Void)?, scan: @escaping @Sendable () -> Index) {
            self.ttl = ttl
            self.onWait = onWait
            self.scan = scan
        }

        func snapshot(refresh: Bool, batchToken: UInt64?) -> Index {
            condition.lock()
            let beforeAnyGen = completedAnyGen
            let neededForcedGen: UInt64 = (refresh && batchToken == nil)
                ? ((inFlight && inFlightForced) ? forcedScanGen : (forcedScanGen &+ 1))
                : 0
            var reportedWait = false

            while true {
                if let token = batchToken {
                    if completedBatchToken >= token, let cached {
                        condition.unlock()
                        return cached
                    }
                } else if refresh {
                    if completedForcedGen >= neededForcedGen, let cached {
                        condition.unlock()
                        return cached
                    }
                } else {
                    if let cached, (Date() < expiresAt || completedAnyGen > beforeAnyGen) {
                        condition.unlock()
                        return cached
                    }
                }

                if inFlight {
                    if !reportedWait {
                        reportedWait = true
                        onWait?()
                    }
                    condition.wait()
                    continue
                }

                let isForced = refresh || batchToken != nil
                inFlight = true
                inFlightForced = isForced
                let myForcedGen: UInt64
                if isForced {
                    forcedScanGen &+= 1
                    myForcedGen = forcedScanGen
                } else {
                    myForcedGen = 0
                }
                condition.unlock()

                let fresh = scan()

                condition.lock()
                cached = fresh
                expiresAt = Date().addingTimeInterval(ttl)
                completedAnyGen &+= 1
                if isForced {
                    completedForcedGen = myForcedGen
                }
                if let token = batchToken, token > completedBatchToken {
                    completedBatchToken = token
                }
                inFlight = false
                inFlightForced = false
                condition.broadcast()
                condition.unlock()
                return fresh
            }
        }
    }

    private let cache: IndexCache

    public init(
        homeDir: String,
        paseoHome: String? = nil,
        cacheTTL: TimeInterval = 5,
        onScan: (@Sendable () -> Void)? = nil,
        onWait: (@Sendable () -> Void)? = nil
    ) {
        let userHome = URL(fileURLWithPath: homeDir, isDirectory: true)
        let resolvedHome: URL
        if let path = paseoHome, !path.isEmpty {
            if path == "~" {
                resolvedHome = userHome
            } else if path.hasPrefix("~/") {
                resolvedHome = userHome.appendingPathComponent(String(path.dropFirst(2)), isDirectory: true)
            } else {
                resolvedHome = URL(fileURLWithPath: path, isDirectory: true)
            }
        } else {
            resolvedHome = userHome.appendingPathComponent(".paseo", isDirectory: true)
        }
        self.cache = IndexCache(ttl: cacheTTL, onWait: onWait) {
            onScan?()
            return Self.scan(home: resolvedHome)
        }
    }

    public func lookup(
        agent: AgentId,
        sessionId: String,
        refresh: Bool = false,
        batchToken: UInt64? = nil
    ) -> JumpTarget? {
        guard agent.isResumable, Validation.isSessionUUID(sessionId) else { return nil }
        let index = cache.snapshot(refresh: refresh, batchToken: batchToken)
        guard let serverId = index.serverId, !serverId.isEmpty else { return nil }
        let provider = agent == .claudeCode ? "claude" : "codex"
        let key = SessionKey(provider: provider, sessionId: sessionId.lowercased())
        guard case .unique(let match) = index.matches[key],
              Self.deepLink(serverId: serverId, agentId: match) != nil else { return nil }
        return .paseo(serverId: serverId, id: match)
    }

    static func deepLink(serverId: String, agentId: String) -> String? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        guard !serverId.isEmpty, serverId != ".", serverId != "..",
              let server = serverId.addingPercentEncoding(withAllowedCharacters: allowed),
              Validation.isSessionUUID(agentId) else { return nil }
        return "paseo://h/\(server)/agent/\(agentId)"
    }

    private static func scan(home: URL) -> Index {
        guard let serverId = try? String(contentsOf: home.appendingPathComponent("server-id"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !serverId.isEmpty else {
            return Index(serverId: nil, matches: [:])
        }

        let agents = home.appendingPathComponent("agents", isDirectory: true)
        let rootEntries = entries(in: agents)
        var files = rootEntries
        for entry in rootEntries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            files.append(contentsOf: entries(in: entry))
        }

        let decoder = JSONDecoder()
        var matches: [SessionKey: Match] = [:]
        for file in files where file.pathExtension == "json" {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: file),
                  let record = try? decoder.decode(AgentRecord.self, from: data),
                  record.archivedAt == nil,
                  let persistence = record.persistence,
                  persistence.provider == "claude" || persistence.provider == "codex",
                  Validation.isSessionUUID(persistence.sessionId),
                  Validation.isSessionUUID(record.id) else { continue }

            let key = SessionKey(provider: persistence.provider, sessionId: persistence.sessionId.lowercased())
            switch matches[key] {
            case nil:
                matches[key] = .unique(record.id)
            case .unique(let existing) where existing == record.id:
                break
            case .unique, .ambiguous:
                matches[key] = .ambiguous
            }
        }

        return Index(serverId: serverId, matches: matches)
    }

    private static func entries(in directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
    }
}
