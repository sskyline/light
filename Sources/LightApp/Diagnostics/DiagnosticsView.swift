import LightCore
import SwiftUI

struct DiagnosticsView: View {
    let model: DiagnosticsModel
    let onBack: () -> Void
    private var showInstallDetailState = SwiftUI.State(initialValue: false)
    private var showInstallDetail: Bool {
        get { showInstallDetailState.wrappedValue }
        nonmutating set { showInstallDetailState.wrappedValue = newValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    onBack()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(LightTheme.textDim)
                        Text("连接与诊断")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(LightTheme.heading)
                    }
                    .contentShape(Rectangle())
                }
                .help("返回会话")

                Spacer()

                Button("刷新") {
                    model.refresh()
                }
                .accessibilityIdentifier("refresh-diagnostics")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LightTheme.textDim)
            }
            .padding(.horizontal, 16)
            .padding(.top, 15)
            .padding(.bottom, 10)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 9) {
                    if !model.error.isEmpty {
                        Text(model.error)
                            .font(.system(size: 11.5))
                            .foregroundStyle(LightTheme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let report = model.report {
                        diagnosticsCard {
                            Text("本地事件服务")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(LightTheme.text)
                            VStack(spacing: 4) {
                                factRow("状态", report.service.status, valueColor: report.service.running ? LightTheme.connected : LightTheme.warning)
                                factRow("地址", report.service.address, mono: true)
                                factRow("模式", "仅本机 · 原生 Swift · 无云端")
                            }
                            .padding(.top, 4)
                        }

                        if !report.adapters.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Agent 接入")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(LightTheme.textDim)
                                    .padding(.leading, 3)

                                ForEach(report.adapters) { adapter in
                                    diagnosticsCard {
                                        HStack(alignment: .firstTextBaseline) {
                                            Text(adapter.name)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(LightTheme.text)
                                            Spacer()
                                            Text(adapter.status)
                                                .font(.system(size: 11))
                                                .foregroundStyle(adapter.configured ? LightTheme.connected : LightTheme.warning)
                                        }
                                        if let assessment = adapter.assessment {
                                            Text(assessment.text)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(assessment.needsAttention ? LightTheme.warning : LightTheme.text)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        if let path = adapter.configPath {
                                            Text(path)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(LightTheme.textDim)
                                                .textSelection(.enabled)
                                                .padding(.top, 2)
                                        }
                                        if let received = adapter.received {
                                            Text("最近事件  \(received)")
                                                .font(.system(size: 11))
                                                .foregroundStyle(LightTheme.textDim)
                                                .padding(.top, 3)
                                        }
                                    }
                                }
                            }
                        }

                        if let failure = report.lastFailure {
                            diagnosticsCard {
                                Text("上次跳转失败")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(LightTheme.text)
                                Text("\(failure.target) · \(failure.at)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(LightTheme.textDim)
                                    .padding(.top, 2)
                                Text(failure.reason)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(LightTheme.warning)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.top, 3)
                            }
                        }
                    } else if model.error.isEmpty {
                        Text("正在检查连接…")
                            .font(.system(size: 12))
                            .foregroundStyle(LightTheme.textDim)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }

            Rectangle()
                .fill(LightTheme.rule)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                if let outcome = model.report?.lastInstall {
                    Button {
                        showInstallDetail.toggle()
                    } label: {
                        HStack {
                            Text((outcome.ok ? "✓ " : "") + outcome.summary)
                                .font(.system(size: 12))
                                .foregroundStyle(outcome.ok ? LightTheme.connected : LightTheme.warning)
                            Spacer()
                            HStack(spacing: 3) {
                                Text("详情")
                                Image(systemName: showInstallDetail ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9))
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(LightTheme.textDim)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }

                    if showInstallDetail {
                        ScrollView(.vertical) {
                            Text(outcome.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(LightTheme.textDim)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 110)

                        if outcome.ok {
                            installButton(outcome: outcome)
                        }
                    }
                }

                if model.report?.lastInstall?.ok != true {
                    installButton(outcome: model.report?.lastInstall)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 10)
        }
    }

    @ViewBuilder
    private func installButton(outcome: InstallOutcome?) -> some View {
        let title: String = {
            if model.isInstalling { return "正在接入…" }
            guard let outcome else { return "接入 Hooks" }
            return outcome.ok ? "重新接入" : "重试"
        }()

        Button {
            model.install()
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LightTheme.text)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
        }
        .opacity(model.isInstalling ? 0.55 : 1)
        .disabled(model.isInstalling)
    }

    @ViewBuilder
    private func diagnosticsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            content()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(LightTheme.cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(LightTheme.cardBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func factRow(_ label: String, _ value: String, valueColor: Color = LightTheme.text, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(LightTheme.textDim)
            Spacer()
            Text(value)
                .font(mono ? .system(size: 11.5, design: .monospaced) : .system(size: 11.5))
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
