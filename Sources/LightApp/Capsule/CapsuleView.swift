import AppKit
import LightCore
import SwiftUI

struct CapsuleView: View {
    let vm: LightViewModel
    let onSizeChanged: (CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var pillWidth = SwiftUI.State(initialValue: CGFloat(56))
    private var windowWidth = SwiftUI.State(initialValue: CGFloat(56))

    var body: some View {
        let minimal = vm.list.activeAgents.isEmpty
        let agents = vm.list.activeAgents
        let grouped = vm.list.activeByAgent

        ZStack {
            if minimal {
                IdleGripView(isOpen: vm.isPanelOpen, isHighlighted: vm.isHoveringCapsule || vm.isPanelOpen)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Light 会话")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { vm.clickCapsule(agent: nil) }
                    .onTapGesture {
                        vm.clickCapsule(agent: nil)
                    }
            } else {
                HStack(spacing: 12) {
                    ForEach(Array(agents.enumerated()), id: \.element) { idx, agent in
                        if idx > 0 {
                            Rectangle()
                                .fill(LightTheme.hairline)
                                .frame(width: 1, height: 14)
                        }
                        if let list = grouped[agent] {
                            AgentPillView(
                                agent: agent,
                                sessionsByPriority: list,
                                clock: vm.clock
                            ) {
                                vm.clickCapsule(agent: agent)
                            }
                        }
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, vm.list.hasUnreadApprovals ? 22 : 16)
            }
        }
        .fixedSize()
        .background {
            GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size.width, initial: true) { _, width in
                    resize(to: max(56, ceil(width)))
                }
            }
        }
        .frame(width: pillWidth.wrappedValue, height: 36)
        .background { capsuleBackground }
        .overlay(alignment: .trailing) {
            if vm.list.hasUnreadApprovals {
                Circle()
                    .fill(LightTheme.approval)
                    .frame(width: 5, height: 5)
                    .padding(.trailing, 9)
                    .allowsHitTesting(false)
                    .accessibilityLabel("有未读的自动审批失败")
            }
        }
        .clipShape(Capsule())
        .overlay(
            CapsuleHoverArea { inside in vm.isHoveringCapsule = inside }
        )
        .frame(width: windowWidth.wrappedValue, height: 36)
        .environment(\.colorScheme, .dark)
    }

    private var capsuleColor: Color {
        let highlighted = vm.isHoveringCapsule || vm.isPanelOpen
        if reduceTransparency { return highlighted ? LightTheme.opaqueHover : LightTheme.opaquePanel }
        return highlighted ? LightTheme.capsuleHover : LightTheme.capsule
    }

    private var capsuleBackground: some View {
        Capsule(style: .continuous)
            .fill(capsuleColor)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: vm.isHoveringCapsule || vm.isPanelOpen)
            .overlay(
                Capsule(style: .continuous)
                    .fill(LightTheme.glassSheen)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(LightTheme.capsuleBorder(for: vm.list.active.first?.status ?? .idle), lineWidth: 1)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.20), Color.clear, Color(red: 205/255, green: 222/255, blue: 248/255, opacity: 0.07)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.5
                    )
                    .padding(0.5)
            )
    }

    private func resize(to width: CGFloat) {
        guard pillWidth.wrappedValue != width else { return }
        // Reserve the larger frame until the visible capsule has finished shrinking.
        if width > windowWidth.wrappedValue {
            windowWidth.wrappedValue = width
            onSizeChanged(CGSize(width: width, height: 36))
        }
        let animation: Animation? = reduceMotion || vm.isDraggingCapsule ? nil : .smooth(duration: 0.24)
        withAnimation(animation, completionCriteria: .removed) {
            pillWidth.wrappedValue = width
        } completion: {
            guard pillWidth.wrappedValue == width, windowWidth.wrappedValue != width else { return }
            windowWidth.wrappedValue = width
            onSizeChanged(CGSize(width: width, height: 36))
        }
    }
}

private struct IdleGripView: View {
    let isOpen: Bool
    let isHighlighted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color = isHighlighted ? LightTheme.heading : LightTheme.idle
        ZStack {
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(width: isOpen ? 7 : 9, height: 1.5)
                .offset(x: isOpen ? -2.2 : -3.5, y: isOpen ? -0.5 : 0)
                .rotationEffect(.degrees(isOpen ? -42 : 0), anchor: .center)

            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(width: isOpen ? 7 : 9, height: 1.5)
                .offset(x: isOpen ? 2.2 : 3.5, y: isOpen ? -0.5 : 0)
                .rotationEffect(.degrees(isOpen ? 42 : 0), anchor: .center)
        }
        .frame(width: 56, height: 36)
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.8), value: isOpen)
    }
}
