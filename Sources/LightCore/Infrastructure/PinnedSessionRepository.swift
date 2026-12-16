import Darwin
import Foundation

/// Version 1 is also read by earlier Light builds. Keep derived state and live workers out of it.
struct SessionPin: Encodable, Sendable {
    let key: String
    let agent: AgentId
    let sessionId: String
    let lastPrompt: String?
    let lastEventAt: String
    let turnEnd: TurnEnd?
    let recent: [LightEvent]
    let cwd: String?
    let resumeId: String?
    let jump: JumpTarget?

    init(_ session: SessionRecord, jump: JumpTarget?) {
        key = session.key
        agent = session.identity.agent
        sessionId = session.identity.displayID
        lastPrompt = session.lastPrompt
        lastEventAt = session.lastEventAt
        turnEnd = session.active ? nil : session.turn.end
        recent = session.recent
        cwd = session.cwd
        resumeId = agent.isResumable ? session.identity.metadataID : nil
        self.jump = jump
    }
}

struct PinnedSessionRepository: Sendable {
    struct LoadResult {
        var records: [SessionRecord] = []
        var targets: [String: JumpTarget] = [:]
        var warning: String?
    }

    private struct File: Encodable {
        let version = 1
        let sessions: [SessionPin]
    }

    let url: URL

    func load() -> LoadResult {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return LoadResult()
        } catch {
            return LoadResult(warning: "无法读取固定会话，已暂停写入。请检查文件权限。")
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["sessions"] as? [Any] else {
            return LoadResult(warning: "固定会话文件格式异常，已保留原文件并暂停写入。")
        }
        guard root["version"] == nil || root["version"] as? Int == 1 else {
            return LoadResult(warning: "固定会话来自不兼容的版本，已保留原文件并暂停写入。")
        }
        let fallback = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        var result = LoadResult()
        var seen = Set<String>()
        for entry in entries {
            guard let raw = entry as? [String: Any], let session = Self.decode(raw, fallback: fallback),
                  seen.insert(session.key).inserted else {
                result.warning = "部分固定会话无法读取，已保留原文件并暂停写入。"
                continue
            }
            result.records.append(session)
            // Navigation is optional. Removing an integration must not delete a user's pin.
            if let object = raw["jump"] as? [String: Any],
               let data = try? JSONSerialization.data(withJSONObject: object),
               let decoded = try? JSONDecoder().decode(JumpTarget.self, from: data),
               let target = SessionNavigation.validatePersistedJump(agent: session.identity.agent, target: decoded) {
                if case .codex(let id) = target, id != session.identity.metadataID { continue }
                result.targets[session.key] = target
            }
        }
        return result
    }

    private static func decode(_ raw: [String: Any], fallback: Date) -> SessionRecord? {
        guard let key = raw["key"] as? String, let identity = SessionIdentity(key: key),
              identity.key == key, identity.agent.rawValue == raw["agent"] as? String,
              let short = raw["sessionId"] as? String,
              (identity.metadataID == nil ? short : short.lowercased()) == identity.displayID else { return nil }
        let timestamp = (raw["lastEventAt"] as? String).flatMap { ISO8601Date.parse($0) != nil ? $0 : nil }
        var record = SessionRecord(identity: identity, isPinned: true,
                                   lastPrompt: Validation.truncate(raw["lastPrompt"] as? String, max: 400),
                                   lastEventAt: timestamp ?? ISO8601Date.string(from: fallback),
                                   cwd: Validation.sanitizeCwd(raw["cwd"] as? String), ended: true)
        if let end = raw["turnEnd"] as? [String: Any], let type = (end["type"] as? String).flatMap(TurnEnd.Kind.init),
           let date = end["timestamp"] as? String, ISO8601Date.parse(date) != nil {
            record.turn.end = TurnEnd(type: type, timestamp: date)
        }
        for entry in raw["recent"] as? [Any] ?? [] {
            if record.recent.count >= SessionEngine.recentCap { break }
            guard let row = entry as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: row),
                  var event = try? JSONDecoder().decode(LightEvent.self, from: data),
                  event.agent == identity.agent, ISO8601Date.parse(event.timestamp) != nil else { continue }
            event.sessionId = identity.displayID
            event.tool = Validation.truncate(event.tool, max: 80)
            event.toolTarget = Validation.truncate(event.toolTarget, max: 160)
            event.toolCallId = event.toolCallId.flatMap { (1...256).contains($0.count) ? $0 : nil }
            event.message = Validation.truncate(event.message, max: 400)
            event.approvalId = event.approvalId.flatMap { $0 > 0 ? $0 : nil }
            record.recent.append(event)
        }
        return record
    }

    func save(_ pins: [SessionPin]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(File(sessions: pins))
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Create privately in the destination directory, then atomically replace the whole snapshot.
        let tmp = directory.appendingPathComponent(".light-pins-\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
        guard rename(tmp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

/// The store owns scheduling and warnings. Only immutable snapshots cross to the file queue.
/// Replacing a queued snapshot is safe because every write includes the entire pinned list.
final class PinStorage {
    private let io = DispatchQueue(label: "com.light.pin-writer", qos: .utility)
    private var repository: PinnedSessionRepository?
    private var readOnly = false
    private var pending: DispatchWorkItem?
    private var revision: UInt64 = 0
    private(set) var warning: String?
    private static let failed = "固定会话保存失败。请检查磁盘空间和文件权限后重试。"

    func attach(path: String, mode: StateStore.PersistenceMode) -> PinnedSessionRepository.LoadResult {
        detach()
        let file = PinnedSessionRepository(url: URL(fileURLWithPath: path))
        let loaded = file.load()
        warning = loaded.warning
        repository = file
        readOnly = mode == .readOnly || loaded.warning != nil
        return loaded
    }

    func detach() {
        // No old write can outlive the directory lock or leak into another profile.
        io.sync {}
        revision &+= 1
        pending = nil
        repository = nil
        readOnly = false
        warning = nil
    }

    func commit(_ pins: [SessionPin]) -> Bool {
        guard !readOnly else { return false }
        guard let repository else { return true }
        revision &+= 1
        pending = nil
        let saved = io.sync { (try? repository.save(pins)) != nil }
        warning = saved ? nil : Self.failed
        return saved
    }

    func enqueue(_ pins: [SessionPin], completion: @escaping @Sendable (UInt64, Bool) -> Void) -> DispatchWorkItem? {
        guard !readOnly, let repository else { return nil }
        revision &+= 1
        pending?.cancel()
        let job = DispatchWorkItem { [revision] in
            let saved = (try? repository.save(pins)) != nil
            completion(revision, saved)
        }
        pending = job
        io.async(execute: job)
        return job
    }

    func finish(_ ticket: UInt64, saved: Bool) -> Bool {
        guard ticket == revision else { return false }
        pending = nil
        let before = warning
        warning = saved ? nil : Self.failed
        return warning != before
    }
}
