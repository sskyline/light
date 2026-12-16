import LightCore
import SwiftUI

struct SessionRowView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let vm: LightViewModel
    let session: SessionState
    let shortID: String?
    let expanded: Bool
    var group: SessionGroup? = nil
    let toggle: () -> Void

    private var activity: SessionState { group?.activity ?? session }

    private var hoveredState = SwiftUI.State(initialValue: false)
    private var hovered: Bool {
        get { hoveredState.wrappedValue }
        nonmutating set { hoveredState.wrappedValue = newValue }
    }

    private var statusText: String {
        let action = expanded ? ToolActivity.currentToolAction(activity) : nil
        switch activity.status {
        case .idle: return "空闲"
        case .working: return action ?? "工作中"
        case .waiting: return "工作中"
        case .autoApprovalFailed: return "自动审批失败"
        case .done: return "刚完成"
        case .error: return "出错"
        }
    }

    private var runningSubagentSuffix: String? {
        guard (activity.status == .working || activity.status == .waiting),
              activity.activeSubagentCount > 0 else { return nil }
        return "（\(activity.activeSubagentCount) 子代理）"
    }

    private var statusColor: Color {
        switch activity.status {
        case .working, .waiting: return LightTheme.working
        case .autoApprovalFailed: return LightTheme.approval
        case .done: return LightTheme.done
        case .error: return LightTheme.error
        case .idle: return LightTheme.textDim
        }
    }

    var body: some View {
        let title = vm.list.title(for: session)
        let agentName = session.agent.fullName + (shortID.map { " #\($0)" } ?? "")
        let idle = activity.status == .idle
        let jumpTarget = vm.effectiveJumpTarget(for: session)
        let jumpLabel = jumpTarget?.label(idle: idle)
        let hasUnread = group?.hasUnread ?? (session.unreadApprovals?.isEmpty == false)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Button(action: toggle) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(hovered ? LightTheme.heading : LightTheme.textDim)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: expanded)
                            .frame(width: 9)

                        if idle {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                if hasUnread {
                                    Circle()
                                        .fill(LightTheme.approval)
                                        .frame(width: 5, height: 5)
                                        .help("有未读的自动审批失败")
                                }
                                if let title {
                                    Text(title)
                                        .font(.system(size: 13.5, weight: .regular))
                                        .foregroundStyle(LightTheme.text.opacity(0.74))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .help(title)
                                }
                                Text(agentName)
                                    .font(.system(size: 11))
                                    .foregroundStyle(LightTheme.textMuted)
                                    .fixedSize()
                                Spacer(minLength: 4)
                                SessionTimeLabel(activity: activity, clock: vm.clock)
                            }
                            .padding(.vertical, 2)
                        } else {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .center, spacing: 6) {
                                    if hasUnread {
                                        Circle()
                                            .fill(LightTheme.approval)
                                            .frame(width: 5, height: 5)
                                            .help("有未读的自动审批失败")
                                    }
                                    if let title {
                                        Text(title)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(LightTheme.text)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .help(title)
                                    } else {
                                        Text(agentName)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(LightTheme.text)
                                    }
                                }

                                HStack(spacing: 5) {
                                    if title != nil {
                                        Text(agentName)
                                            .font(.system(size: 11))
                                            .foregroundStyle(LightTheme.textMuted)
                                            .fixedSize()
                                        Text("·")
                                            .font(.system(size: 11))
                                            .foregroundStyle(LightTheme.textMuted)
                                    }

                                    HStack(spacing: 3) {
                                        if activity.status == .done || activity.status == .error || activity.status == .autoApprovalFailed {
                                            StatusMarkView(status: activity.status)
                                        }
                                        Text(activity.key == session.key ? statusText : "追问 · " + statusText)
                                            .font(.system(size: 12))
                                            .foregroundStyle(statusColor)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        if let suffix = runningSubagentSuffix {
                                            Text(suffix)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(statusColor.opacity(0.9))
                                                .fixedSize()
                                        }
                                    }

                                    SessionTimeLabel(activity: activity, clock: vm.clock)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityHint(expanded ? "收起会话进展" : "展开会话进展")
                .accessibilityIdentifier("session-toggle-\(session.key)")

                HStack(spacing: 0) {
                    if expanded {
                        Menu {
                            Button("从列表移除", role: .destructive) {
                                vm.removeSession(session.key)
                            }
                            .disabled(vm.isReadOnly)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(vm.isReadOnly ? LightTheme.textDim.opacity(0.35) : LightTheme.textDim)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(vm.isReadOnly)
                        .accessibilityLabel("会话更多操作")
                        .help("会话更多操作")
                    }

                    let showPin = session.isPinned || hovered || expanded
                    Button {
                        vm.togglePin(session)
                    } label: {
                        Image(systemName: session.isPinned ? "pin.fill" : "pin")
                            .font(.system(size: 11, weight: .medium))
                            .rotationEffect(.degrees(session.isPinned ? 0 : 32))
                            .foregroundStyle(session.isPinned ? LightTheme.pinned : LightTheme.textDim)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .opacity(showPin ? (vm.isReadOnly ? 0.45 : 1) : 0)
                    .disabled(vm.isReadOnly)
                    .allowsHitTesting(showPin && !vm.isReadOnly)
                    .accessibilityHidden(!showPin)
                    .accessibilityLabel(session.isPinned ? "取消固定" : "固定会话")
                    .accessibilityIdentifier("pin-" + session.key)
                    .help(session.isPinned ? "取消固定" : "固定会话（免自动清理）")

                    // Keep the slot even when there is no jump target so the
                    // title and time labels line up with rows that have one.
                    ZStack {
                        if let jumpLabel {
                            let opening = vm.opening.isOpening(session.key)
                            Button {
                                vm.openSession(session)
                            } label: {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(opening ? LightTheme.textDim.opacity(0.45) : LightTheme.textDim)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .disabled(opening)
                            .accessibilityLabel(jumpLabel)
                            .help(jumpLabel)
                        }
                    }
                    .frame(width: 24, height: 24)
                }
            }
            .onHover { inside in
                hovered = inside
            }

            if let failure = vm.opening.failure(session.key), let message = failure.message {
                VStack(alignment: .leading, spacing: 5) {
                    Text(message)
                    if failure.canResumeInNewTab && jumpTarget == .rex {
                        Button {
                            vm.openSession(session, allowUnverifiedRestore: true)
                        } label: {
                            Text("在新标签页恢复")
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(LightTheme.surfaceHover, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
                .font(.system(size: 11.5))
                .foregroundStyle(LightTheme.warning)
                .padding(.top, 4)
                .padding(.leading, 15)
            }

            if expanded {
                TaskProgressView(
                    recent: session.recent,
                    unread: session.unreadApprovals ?? [],
                    subagents: session.subagents ?? [],
                    clock: vm.clock,
                    onAcknowledgeDisplayed: {
                        vm.acknowledgeDisplayedApprovals(session)
                    }
                )
                .padding(.top, 10)
                .padding(.leading, 14)
            }
        }
    }
}
