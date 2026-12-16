import LightCore
import SwiftUI

struct AgentPillView: View {
    let agent: AgentId
    let sessionsByPriority: [SessionState]
    let clock: DisplayClock
    let onTap: () -> Void

    var body: some View {
        let active = sessionsByPriority.first
        let status = active?.status ?? .idle
        let count = sessionsByPriority.count
        let busyCount = sessionsByPriority.filter {
            $0.status == .working || $0.status == .waiting || $0.status == .autoApprovalFailed
        }.count
        let countBadge: String? = count > 1
            ? "×\(count)\(busyCount > 0 && busyCount < count ? " · \(busyCount)忙" : "")"
            : nil

        Button(action: onTap) {
            label(status: status, countBadge: countBadge)
                .frame(height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(StableLabelButtonStyle())
    }

    private func label(status: AgentStatus, countBadge: String?) -> some View {
        HStack(spacing: 7) {
            if status != .working && status != .waiting {
                StatusMarkView(status: status)
            }

            Text(agent.shortName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(LightTheme.text)
                .fixedSize()

            if let countBadge {
                Text(countBadge)
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(LightTheme.textDim)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(LightTheme.rule, lineWidth: 1)
                    )
                    .fixedSize()
            }

            chipView(status: status)
                .fixedSize()
        }
    }

    @ViewBuilder
    private func chipView(status: AgentStatus) -> some View {
        switch status {
        case .done:
            Text("完成")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LightTheme.done)
        case .error:
            Text("出错")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LightTheme.error)
        case .autoApprovalFailed:
            Text("自动审批失败")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LightTheme.approval)
        case .working, .waiting:
            HStack(spacing: 4) {
                Text("工作中")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LightTheme.working)
                CapsuleElapsed(startedAt: sessionsByPriority.first?.startedAt, clock: clock)
            }
        case .idle:
            Text("空闲")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LightTheme.textDim)
        }
    }
}

private struct CapsuleElapsed: View {
    let startedAt: String?
    let clock: DisplayClock

    var body: some View {
        let timeText = TimeFormatting.shortElapsed(from: startedAt, now: clock.now)
        if !timeText.isEmpty {
            Text("·")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LightTheme.textDim)
            // Keep the timer's right edge and the agent name stationary as digits change.
            let sample = timeText.contains("h") ? "00h00m" : (timeText.contains("m") ? "00m00s" : "00s")
            ZStack(alignment: .trailing) {
                Text(sample).hidden().accessibilityHidden(true)
                Text(timeText)
            }
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundStyle(LightTheme.working)
        }
    }
}
