import LightCore
import SwiftUI

struct TaskProgressView: View {
    let recent: [LightEvent]
    let unread: [LightEvent]
    let subagents: [SubagentState]
    let clock: DisplayClock
    let onAcknowledgeDisplayed: () -> Void

    private var inspectedState = SwiftUI.State<LightEvent?>(initialValue: nil)
    private var expandedEntryIdState = SwiftUI.State<String?>(initialValue: nil)
    private var subagentsExpandedState = SwiftUI.State<Bool>(initialValue: false)
    private var seenUnreadState = SwiftUI.State<[LightEvent]>(initialValue: [])
    private var inspected: LightEvent? {
        get { inspectedState.wrappedValue }
        nonmutating set { inspectedState.wrappedValue = newValue }
    }
    private var expandedEntryId: String? {
        get { expandedEntryIdState.wrappedValue }
        nonmutating set { expandedEntryIdState.wrappedValue = newValue }
    }
    private var subagentsExpanded: Bool {
        get { subagentsExpandedState.wrappedValue }
        nonmutating set { subagentsExpandedState.wrappedValue = newValue }
    }
    private var seenUnread: [LightEvent] {
        get { seenUnreadState.wrappedValue }
        nonmutating set { seenUnreadState.wrappedValue = newValue }
    }

    private var displayUnread: [LightEvent] {
        guard !seenUnread.isEmpty else { return unread }
        var seenIds = Set<Int>()
        var combined: [LightEvent] = []
        for event in unread + seenUnread {
            if let aid = event.approvalId {
                guard seenIds.insert(aid).inserted else { continue }
            }
            combined.append(event)
        }
        return combined
    }

    private func markUnreadSeen() {
        guard !unread.isEmpty else { return }
        seenUnread = displayUnread
        DispatchQueue.main.async {
            onAcknowledgeDisplayed()
        }
    }

    var body: some View {
        let visible = ProgressOrder.selectVisibleProgressEvents(recent: recent, unread: displayUnread, inspected: inspected)
        Group {
            if visible.isEmpty && subagents.isEmpty {
                Text("暂无任务进展")
                    .font(.system(size: 11))
                    .foregroundStyle(LightTheme.textDim)
            } else {
                let entries = ToolActivity.toProgressEntries(visible)
                VStack(alignment: .leading, spacing: 0) {
                    if !subagents.isEmpty {
                        SubagentsProgressRow(
                            subagents: subagents,
                            clock: clock,
                            isLast: entries.isEmpty,
                            expanded: subagentsExpanded,
                            onFailureInspect: markUnreadSeen
                        ) {
                            subagentsExpanded.toggle()
                        }
                    }
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        ProgressEntryRow(
                            entry: entry,
                            isLast: idx == entries.count - 1,
                            expanded: expandedEntryId == entry.id
                        ) {
                            let opening = expandedEntryId != entry.id
                            expandedEntryId = opening ? entry.id : nil
                            if opening, let first = entry.events.first {
                                if first.approvalId != nil {
                                    inspected = first
                                    markUnreadSeen()
                                } else {
                                    inspected = nil
                                }
                            } else {
                                inspected = nil
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            markUnreadSeen()
        }
        .onChange(of: recent.isEmpty) { _, isEmpty in
            if isEmpty && unread.isEmpty {
                seenUnread = []
                inspected = nil
            }
        }
    }
}
