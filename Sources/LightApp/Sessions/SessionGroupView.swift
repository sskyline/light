import LightCore
import SwiftUI

struct SessionGroupView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let vm: LightViewModel
    let group: SessionGroup
    let selected: String?
    let labels: [String: String]
    private var showOlderChildrenState = SwiftUI.State(initialValue: false)
    private var showOlderChildren: Bool {
        get { showOlderChildrenState.wrappedValue }
        nonmutating set { showOlderChildrenState.wrappedValue = newValue }
    }

    var body: some View {
        let expanded = selected == group.id || group.children.contains { $0.key == selected }
        let activeChildren = group.children.filter { $0.status != .idle }
        let idleChildren = group.children.filter { $0.status == .idle }
        let shouldFoldOlder = idleChildren.count > 3
        let visibleChildren: [SessionState] = {
            guard shouldFoldOlder && !showOlderChildren else { return group.children }
            var list = activeChildren + Array(idleChildren.prefix(2))
            if let selected,
               let selectedIdle = idleChildren.dropFirst(2).first(where: { $0.key == selected }) {
                list.append(selectedIdle)
            }
            return list
        }()
        let hiddenCount = max(0, group.children.count - visibleChildren.count)

        VStack(alignment: .leading, spacing: 6) {
            SessionRowView(vm: vm, session: group.root, shortID: labels[group.id], expanded: expanded,
                           group: group.children.isEmpty ? nil : group) {
                vm.selection = expanded ? .collapsed : .selected(group.id)
            }
            if expanded {
                ForEach(visibleChildren) { child in
                    SessionRowView(vm: vm, session: child, shortID: labels[child.key], expanded: selected == child.key) {
                        vm.selection = .selected(selected == child.key ? group.id : child.key)
                    }
                    .id(child.key)
                    .padding(.leading, 14)
                }
                if shouldFoldOlder {
                    Button {
                        showOlderChildren.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .rotationEffect(.degrees(showOlderChildren ? 90 : 0))
                                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: showOlderChildren)
                            Text(showOlderChildren ? "收起历史追问" : "还有 \(hiddenCount) 条历史追问")
                                .font(.system(size: 11))
                            Spacer()
                        }
                        .foregroundStyle(LightTheme.textDim)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .padding(.leading, 20)
                }
            }
        }
    }
}
