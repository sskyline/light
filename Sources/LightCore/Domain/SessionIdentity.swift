import Foundation

/// Only the full identifier is a key. A shortened ID is for display and legacy /state clients.
struct SessionIdentity: Hashable, Sendable {
    let agent: AgentId
    let id: String
    let key: String
    let displayID: String
    let metadataID: String?

    init(agent: AgentId, rawID: String?) {
        self.agent = agent
        let raw = rawID.flatMap { $0.isEmpty ? nil : $0 } ?? "default"
        metadataID = agent.hasSessionTitles && Validation.isSessionUUID(raw) ? raw.lowercased() : nil
        id = metadataID ?? raw
        key = "\(agent.rawValue)::\(id)"
        displayID = Validation.shortSessionId(id)
    }

    init?(key: String) {
        guard let separator = key.range(of: "::"),
              let agent = AgentId(rawValue: String(key[..<separator.lowerBound])),
              separator.upperBound != key.endIndex else { return nil }
        self.init(agent: agent, rawID: String(key[separator.upperBound...]))
    }
}

/// A new prompt changes the current turn. Child turns keep their own identity.
/// Older Hooks do not send an ID, so absence alone cannot make an event stale.
struct TurnIdentity: Sendable {
    private(set) var id: String?
    private var retired: [String] = []

    mutating func accept(_ rawID: String?, starting: Bool) -> Bool {
        let trimmed = rawID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = trimmed.flatMap { value -> String? in
            guard !value.isEmpty, value.utf8.count <= 256 else { return nil }
            return Validation.isSessionUUID(value) ? value.lowercased() : value
        }
        if let next, retired.contains(next) { return false }
        if starting {
            if let id, id != next {
                retired.append(id)
                if retired.count > 16 { retired.removeFirst() }
            }
            id = next
            return true
        }
        guard let next else { return true }
        if let id { return id == next }
        id = next
        return true
    }
}
