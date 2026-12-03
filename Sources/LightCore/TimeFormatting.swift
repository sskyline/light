import Foundation

public enum TimeFormatting {
    public static func shortElapsed(from iso: String?, now: Date) -> String {
        guard let iso, let start = ISO8601Date.parse(iso) else { return "" }
        let s = Int(now.timeIntervalSince(start))
        guard s >= 0 else { return "" }
        if s < 60 { return "\(s)s" }
        let m = s / 60
        if m < 60 { return "\(m)m\(s % 60)s" }
        return "\(m / 60)h\(m % 60)m"
    }

    public static func panelLabel(for activity: SessionState, now: Date) -> String {
        switch activity.status {
        case .working, .waiting: return panelDuration(from: activity.startedAt, now: now)
        case .idle: return idleLabel(for: activity, now: now)
        case .done, .error, .autoApprovalFailed: return ""
        }
    }

    public static func subagentDuration(_ subagent: SubagentState, now: Date) -> String {
        if subagent.isRunning {
            return panelDuration(from: subagent.startedAt, now: now)
        }
        guard let endIso = subagent.endedAt, let endDate = ISO8601Date.parse(endIso) else {
            return ""
        }
        return panelDuration(from: subagent.startedAt, now: endDate)
    }

    private static func panelDuration(from iso: String?, now: Date) -> String {
        guard let iso, let start = ISO8601Date.parse(iso) else { return "" }
        let s = Int(now.timeIntervalSince(start))
        guard s >= 0 else { return "" }
        if s < 60 { return "\(s)s" }
        let m = s / 60
        if m < 60 { return "\(m)m \(s % 60)s" }
        return "\(m / 60)h \(m % 60)m"
    }

    private static func idleLabel(for session: SessionState, now: Date) -> String {
        let ago = ago(from: session.turnEnd?.timestamp ?? session.lastEventAt, now: now)
        guard !ago.isEmpty else { return "" }
        switch session.turnEnd?.type {
        case .interrupt: return "\(ago)中断"
        case .error: return "\(ago)出错"
        default: return ago
        }
    }

    private static func ago(from timestamp: String, now: Date) -> String {
        guard let ts = ISO8601Date.parse(timestamp) else { return "" }
        let minutes = max(0, Int(now.timeIntervalSince(ts) / 60))
        if minutes == 0 { return "刚刚" }
        if minutes < 60 { return "\(minutes) 分钟前" }
        return "\(minutes / 60) 小时前"
    }
}
