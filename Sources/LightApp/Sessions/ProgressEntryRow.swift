import LightCore
import SwiftUI

struct ProgressEntryRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let entry: ProgressEntry
    let isLast: Bool
    let expanded: Bool
    let onToggle: () -> Void

    var body: some View {
        let isActivity = entry.kind == .activity
        let event = entry.events[0]
        let rows = isActivity ? ToolActivity.activityRows(entry.events) : []
        let detail: String? = {
            if isActivity { return nil }
            if let msg = event.message, !msg.isEmpty { return msg }
            if case .event(.autoApprovalFailed) = entry.kind {
                return [event.tool, "客户端未提供具体原因。"].compactMap { $0 }.joined(separator: " · ")
            }
            return event.tool
        }()
        let canExpand = isActivity || (detail != nil)
        let label: String = {
            if isActivity {
                return entry.events.allSatisfy({ $0.type.isToolEvent }) ? "工具活动" : "运行日志"
            }
            if case .event(let type) = entry.kind {
                return type.displayLabel
            }
            return ""
        }()
        let accent: Color? = {
            switch entry.kind {
            case .event(.autoApprovalFailed): return LightTheme.approval
            case .event(.error): return LightTheme.error
            default: return nil
            }
        }()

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
                Group {
                    if canExpand {
                        Button(action: onToggle) {
                            entryHeader(label: label, accent: accent, isActivity: isActivity, count: rows.count, event: event, canExpand: true)
                        }
                        .accessibilityIdentifier(isActivity ? "activity-group" : "progress-event")
                    } else {
                        entryHeader(label: label, accent: accent, isActivity: isActivity, count: rows.count, event: event, canExpand: false)
                    }
                }

                if !expanded, case .event(.error) = entry.kind, let detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(LightTheme.textDim)
                        .lineLimit(2)
                        .padding(.bottom, 4)
                }

                if expanded {
                    if isActivity {
                        ActivityLogView(rows: rows)
                            .padding(.bottom, 6)
                    } else if let detail {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(LightTheme.textDim)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 8)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func entryHeader(label: String, accent: Color?, isActivity: Bool, count: Int, event: LightEvent, canExpand: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(accent ?? LightTheme.text)
            if isActivity {
                Text("· \(count)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(LightTheme.textDim)
            }
            Spacer(minLength: 4)
            if !(isActivity && expanded) {
                let timeStr = ISO8601Date.formatClockTime(event.timestamp)
                if !timeStr.isEmpty {
                    Text(timeStr)
                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                        .foregroundStyle(LightTheme.textDim)
                }
            }
            if canExpand {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(LightTheme.textDim)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: expanded)
                    .frame(width: 8)
            } else {
                Spacer().frame(width: 8)
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

private struct ActivityLogView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rows: [ActivityRow]
    private var openRowIdState = SwiftUI.State<String?>(initialValue: nil)
    private var openRowId: String? {
        get { openRowIdState.wrappedValue }
        nonmutating set { openRowIdState.wrappedValue = newValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                if idx > 0 {
                    Rectangle()
                        .fill(Color.white.opacity(0.05))
                        .frame(height: 1)
                }

                if row.event.type.isToolEvent {
                    let hasDetail = row.call != nil || row.event.tool != nil || row.event.message != nil
                    let isOpen = openRowId == row.id

                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            guard hasDetail else { return }
                            openRowId = isOpen ? nil : row.id
                        } label: {
                            HStack(spacing: 6) {
                                Text(ToolActivity.activityRowLabel(row))
                                    .font(.system(size: 12))
                                    .foregroundStyle(LightTheme.text)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 4)
                                Text(ToolActivity.toolPhase(row))
                                    .font(.system(size: 11))
                                    .foregroundStyle(LightTheme.textDim)
                                    .fixedSize()
                                let ts = ISO8601Date.formatClockTime(row.event.timestamp)
                                if !ts.isEmpty {
                                    Text(ts)
                                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(LightTheme.textDim)
                                        .fixedSize()
                                }
                                if hasDetail {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 8, weight: .semibold))
                                        .foregroundStyle(LightTheme.textDim)
                                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: isOpen)
                                        .frame(width: 7)
                                }
                            }
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("tool-detail")

                        if isOpen {
                            let records = row.call != nil ? [row.call!, row.event] : [row.event]
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(records.enumerated()), id: \.offset) { _, rec in
                                    VStack(alignment: .leading, spacing: 2) {
                                        let ts = ISO8601Date.formatClockTime(rec.timestamp)
                                        let parts = [rec.type.displayLabel, ts.isEmpty ? nil : ts, rec.tool].compactMap { $0 }
                                        Text(parts.joined(separator: " · "))
                                            .font(.system(size: 11))
                                            .foregroundStyle(LightTheme.textDim)
                                        if let msg = rec.message, msg != rec.tool {
                                            Text(msg)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(LightTheme.text)
                                                .textSelection(.enabled)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                            }
                            .padding(.leading, 8)
                            .padding(.vertical, 4)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(LightTheme.rule).frame(width: 1)
                            }
                            .padding(.bottom, 4)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(row.event.type.displayLabel)
                                .font(.system(size: 11))
                                .foregroundStyle(LightTheme.text)
                            Spacer()
                            let ts = ISO8601Date.formatClockTime(row.event.timestamp)
                            if !ts.isEmpty {
                                Text(ts)
                                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(LightTheme.textDim)
                            }
                        }
                        if let detail = row.event.message ?? row.event.tool {
                            Text(detail)
                                .font(.system(size: 12))
                                .foregroundStyle(LightTheme.textDim)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 5)
                }
            }
        }
        .padding(.leading, 6)
    }
}
