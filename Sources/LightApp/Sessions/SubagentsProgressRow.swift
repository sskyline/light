import LightCore
import SwiftUI

struct SubagentsProgressRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let subagents: [SubagentState]
    let clock: DisplayClock
    let isLast: Bool
    let expanded: Bool
    let onFailureInspect: () -> Void
    let onToggle: () -> Void

    private var accent: Color? {
        if subagents.contains(where: { $0.status == .error }) { return LightTheme.error }
        if subagents.contains(where: { $0.status == .autoApprovalFailed }) { return LightTheme.approval }
        return nil
    }

    private var summaryText: String {
        let failed = subagents.filter(\.isFailure).count
        let running = subagents.filter(\.isRunning).count
        let done = subagents.count - failed - running
        if failed > 0 {
            var parts = ["\(failed) 异常"]
            if running > 0 { parts.append("\(running) 运行中") }
            else if done > 0 { parts.append("\(done) 已完成") }
            return parts.joined(separator: "，")
        }
        if running > 0 && done > 0 {
            return "\(running) 运行中，\(done) 已完成"
        }
        if running > 0 {
            return "\(running) 运行中"
        }
        return "已完成 \(done) 个"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 0) {
                Circle()
                    .fill(accent ?? LightTheme.surface)
                    .overlay(Circle().strokeBorder(accent ?? LightTheme.textDim, lineWidth: 1))
                    .frame(width: 6, height: 6)
                    .padding(.top, 9)

                if !isLast {
                    Rectangle()
                        .fill(LightTheme.hairline)
                        .frame(width: 1)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: 8)

            VStack(alignment: .leading, spacing: 4) {
                Button(action: onToggle) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("子代理")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(accent ?? LightTheme.text)
                        Text("· \(summaryText)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(accent ?? LightTheme.textDim)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(LightTheme.textDim)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: expanded)
                            .frame(width: 8)
                    }
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("subagents-group")

                if expanded {
                    SubagentsListView(subagents: subagents, clock: clock, onFailureInspect: onFailureInspect)
                        .padding(.bottom, 6)
                }
            }
        }
    }
}

private struct SubagentsListView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let subagents: [SubagentState]
    let clock: DisplayClock
    let onFailureInspect: () -> Void

    private var showCompletedState = SwiftUI.State(initialValue: false)
    private var openFailureIdState = SwiftUI.State<String?>(initialValue: nil)
    private var showCompleted: Bool {
        get { showCompletedState.wrappedValue }
        nonmutating set { showCompletedState.wrappedValue = newValue }
    }
    private var openFailureId: String? {
        get { openFailureIdState.wrappedValue }
        nonmutating set { openFailureIdState.wrappedValue = newValue }
    }

    var body: some View {
        let priorityItems = subagents.filter { $0.isFailure || $0.isRunning }
        let completedItems = subagents.filter { !$0.isFailure && !$0.isRunning }
        let foldCompleted = completedItems.count > 3

        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(priorityItems.enumerated()), id: \.element.id) { idx, sub in
                if idx > 0 {
                    Rectangle()
                        .fill(Color.white.opacity(0.05))
                        .frame(height: 1)
                }
                subagentRow(sub)
            }

            if !completedItems.isEmpty {
                if !priorityItems.isEmpty {
                    Rectangle()
                        .fill(Color.white.opacity(0.05))
                        .frame(height: 1)
                }

                if foldCompleted {
                    Button {
                        showCompleted.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Text("已完成 \(completedItems.count) 个子代理")
                                .font(.system(size: 11.5))
                                .foregroundStyle(LightTheme.textDim)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(LightTheme.textDim)
                                .rotationEffect(.degrees(showCompleted ? 90 : 0))
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: showCompleted)
                                .frame(width: 7)
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("subagents-completed-toggle")

                    if showCompleted {
                        ForEach(Array(completedItems.enumerated()), id: \.element.id) { _, sub in
                            Rectangle()
                                .fill(Color.white.opacity(0.04))
                                .frame(height: 1)
                            subagentRow(sub)
                        }
                    }
                } else {
                    ForEach(Array(completedItems.enumerated()), id: \.element.id) { idx, sub in
                        if idx > 0 {
                            Rectangle()
                                .fill(Color.white.opacity(0.05))
                                .frame(height: 1)
                        }
                        subagentRow(sub)
                    }
                }
            }
        }
        .padding(.leading, 6)
    }

    @ViewBuilder
    private func subagentRow(_ sub: SubagentState) -> some View {
        let displayName = sub.name ?? "子代理"

        if sub.isFailure {
            let color = sub.status == .error ? LightTheme.error : LightTheme.approval
            let statusWord = sub.status == .error ? "出错" : "自动审批失败"
            let hasDetail = sub.message?.isEmpty == false
            let isOpen = openFailureId == sub.id
            let ts = ISO8601Date.formatClockTime(sub.endedAt ?? sub.lastEventAt)

            let header = HStack(spacing: 5) {
                StatusMarkView(status: sub.status)
                Text(displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(statusWord)
                    .font(.system(size: 11))
                    .foregroundStyle(color)
                    .fixedSize()
                if !ts.isEmpty {
                    Text(ts)
                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                        .foregroundStyle(LightTheme.textDim)
                        .fixedSize()
                }
                if hasDetail {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(LightTheme.textMuted)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: isOpen)
                }
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())

            VStack(alignment: .leading, spacing: 3) {
                if hasDetail {
                    Button {
                        let opening = !isOpen
                        openFailureId = opening ? sub.id : nil
                        if opening {
                            onFailureInspect()
                        }
                    } label: {
                        header
                    }
                } else {
                    header
                }

                if let msg = sub.message, !msg.isEmpty {
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(LightTheme.textDim)
                        .lineLimit(isOpen ? nil : 2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 15)
                        .padding(.bottom, 4)
                }
            }
        } else if sub.isRunning {
            let action = sub.currentAction ?? "工作中"
            HStack(spacing: 5) {
                Text(displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LightTheme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0.6)
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(LightTheme.textMuted)
                    .fixedSize()
                Text(action)
                    .font(.system(size: 11.5))
                    .foregroundStyle(LightTheme.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0.4)
                Spacer(minLength: 4)
                SubagentTimeLabel(subagent: sub, clock: clock)
            }
            .padding(.vertical, 5)
        } else {
            HStack(spacing: 5) {
                Text(displayName)
                    .font(.system(size: 11.5))
                    .foregroundStyle(LightTheme.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text("已完成")
                    .font(.system(size: 11))
                    .foregroundStyle(LightTheme.textMuted)
                    .fixedSize()
                SubagentTimeLabel(subagent: sub, clock: clock)
            }
            .padding(.vertical, 4)
        }
    }
}
