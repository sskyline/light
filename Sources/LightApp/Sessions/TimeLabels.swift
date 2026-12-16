import LightCore
import SwiftUI

struct SessionTimeLabel: View {
    let activity: SessionState
    let clock: DisplayClock

    var body: some View {
        let idle = activity.status == .idle
        let label = timeLabel
        if !label.isEmpty {
            if !idle {
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(LightTheme.textMuted)
            }
            Text(label)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(LightTheme.textMuted)
                .fixedSize()
        }
    }

    private var timeLabel: String {
        switch activity.status {
        case .idle: return TimeFormatting.panelLabel(for: activity, now: clock.idleNow)
        case .working, .waiting: return TimeFormatting.panelLabel(for: activity, now: clock.now)
        case .error, .done, .autoApprovalFailed: return ""
        }
    }
}

struct SubagentTimeLabel: View {
    let subagent: SubagentState
    let clock: DisplayClock

    var body: some View {
        let running = subagent.isRunning
        let duration = TimeFormatting.subagentDuration(subagent, now: running ? clock.now : .distantPast)
        if !duration.isEmpty {
            if !running {
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(LightTheme.textMuted)
            }
            Text(duration)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(running ? LightTheme.textDim : LightTheme.textMuted)
                .fixedSize()
        }
    }
}
