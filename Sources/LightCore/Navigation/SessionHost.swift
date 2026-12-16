import Foundation

/// A terminal location reported by the Hook or verified by a successful reopen.
/// A desktop fallback alone tells us nothing about which client owns a session.
struct SessionHost: Equatable, Sendable {
    let target: JumpTarget

    init?(_ payload: TerminalPayload?) {
        guard let payload else { return nil }
        switch payload.kind {
        case "rex" where Validation.isRexId(payload.id, kind: "block"):
            if let session = payload.session, !Validation.isRexId(session, kind: "session") { return nil }
            target = .rex(session: payload.session, id: payload.id)
        case "ghostty" where Validation.isSessionUUID(payload.id):
            target = .ghostty(id: payload.id)
        case "iterm" where Validation.extractItermGUID(payload.id) != nil:
            target = .iterm(id: payload.id)
        default:
            return nil
        }
    }

    init?(target: JumpTarget) {
        switch target {
        case .rex(let owner, let id): self.init(TerminalPayload(kind: "rex", id: id, session: owner))
        case .ghostty(let id): self.init(TerminalPayload(kind: "ghostty", id: id))
        case .iterm(let id): self.init(TerminalPayload(kind: "iterm", id: id))
        case .codex, .claudeDesktop, .antigravityApp: return nil
        }
    }

    func preservingOwner(from old: SessionHost?) -> SessionHost {
        if case .rex(nil, let id) = target, let old,
           case .rex(.some, let previous) = old.target, id == previous { return old }
        return self
    }
}
