import LightCore
import SwiftUI

struct ExpandPanelView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let isAboveCapsule: Bool
    let vm: LightViewModel
    let maxHeight: CGFloat
    let panelWidth: CGFloat

    var body: some View {
        Group {
            if vm.showingDiagnostics {
                DiagnosticsView(model: vm.diagnostics, onBack: vm.backFromDiagnostics)
            } else {
                sessionsContent
            }
        }
        .frame(width: panelWidth)
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: !vm.showingDiagnostics)
        .background {
            GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size.height) { _, _ in
                    if !vm.showingDiagnostics { vm.onPanelContentChanged?() }
                }
            }
        }
        // AppKit resizes after layout. Keep the content against the capsule in the old frame too.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: isAboveCapsule ? .bottom : .top)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(reduceTransparency ? LightTheme.opaquePanel : LightTheme.panelTint)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(LightTheme.glassSheen)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(LightTheme.glassEdge, lineWidth: 1)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.18), Color.clear, Color(red: 205/255, green: 222/255, blue: 248/255, opacity: 0.06)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.5
                        )
                        .padding(0.5)
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .buttonStyle(StableLabelButtonStyle())
        .environment(\.colorScheme, .dark)
    }

    private var sessionsContent: some View {
        let active = vm.list.activeGroups
        let idle = vm.list.idleGroups
        let hasClearableEvents = vm.list.hasClearableEvents
        let selected = vm.expandedSessionKey
        let labels = vm.list.duplicateLabels()
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("会话")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(LightTheme.heading)
                    .accessibilityIdentifier("session-list-heading")

                if vm.isReadOnly {
                    Text("只读")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(LightTheme.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(LightTheme.warning.opacity(0.12), in: Capsule())
                        .help(vm.serviceStatus.status)
                }

                Spacer()

                DiagnosticsIconButton {
                    vm.openDiagnostics()
                }

                Menu {
                    Button("清空进展") {
                        vm.clearEvents()
                    }
                    .disabled(!hasClearableEvents || vm.isReadOnly)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(hasClearableEvents && !vm.isReadOnly ? LightTheme.textDim : LightTheme.textDim.opacity(0.35))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(!hasClearableEvents || vm.isReadOnly)
                .accessibilityLabel("会话列表更多操作")
                .help("会话列表更多操作")
            }
            .frame(minHeight: 26)

            if let warning = vm.pinWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(LightTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pin-warning")
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        if !active.isEmpty {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(active) { group in
                                    SessionGroupView(vm: vm, group: group, selected: selected, labels: labels)
                                        .id(group.id)
                                }
                            }
                        }

                        if vm.list.groups.isEmpty {
                            Text("暂无活动会话")
                                .font(.system(size: 12))
                                .foregroundStyle(LightTheme.textDim)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }

                        if !idle.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                if !active.isEmpty {
                                    Rectangle()
                                        .fill(LightTheme.rule)
                                        .frame(height: 1)
                                        .padding(.bottom, 8)
                                }

                                Button {
                                    vm.showIdleSessions.toggle()
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 9, weight: .semibold))
                                            .rotationEffect(.degrees(vm.showIdleSessions ? 90 : 0))
                                            .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: vm.showIdleSessions)
                                        Text("空闲")
                                            .font(.system(size: 12, weight: .regular))
                                        Text("· \(idle.count)")
                                            .font(.system(size: 11).monospacedDigit())
                                            .foregroundStyle(LightTheme.textMuted)
                                        Spacer()
                                    }
                                    .foregroundStyle(LightTheme.textDim)
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }

                                if vm.showIdleSessions {
                                    LazyVStack(alignment: .leading, spacing: 8) {
                                        ForEach(idle) { group in
                                            SessionGroupView(vm: vm, group: group, selected: selected, labels: labels)
                                                .id(group.id)
                                        }
                                    }
                                    .padding(.top, 8)
                                }
                            }
                        }
                    }
                    .padding(.trailing, 2)
                }
                .frame(maxHeight: max(100, maxHeight - 64))
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: vm.revealSessionKey, initial: true) { _, key in
                    guard let key else { return }
                    // Wait for the old detail row to collapse before revealing the new one.
                    DispatchQueue.main.async {
                        guard vm.revealSessionKey == key else { return }
                        vm.revealSessionKey = nil
                        guard vm.expandedSessionKey == key else { return }
                        proxy.scrollTo(key, anchor: .top)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 15)
        .padding(.bottom, 17)
    }
}

private struct DiagnosticsIconButton: View {
    let action: () -> Void
    private var hoveredState = SwiftUI.State(initialValue: false)
    private var hovered: Bool {
        get { hoveredState.wrappedValue }
        nonmutating set { hoveredState.wrappedValue = newValue }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if hovered {
                    Text("连接与诊断")
                        .font(.system(size: 11.5))
                        .foregroundStyle(LightTheme.text)
                }
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hovered ? LightTheme.text : LightTheme.textDim)
                    .frame(width: 24, height: 24)
            }
            .contentShape(Rectangle())
        }
        .onHover { inside in
            hovered = inside
        }
        .accessibilityLabel("连接与诊断")
        .help("连接与诊断")
    }
}
