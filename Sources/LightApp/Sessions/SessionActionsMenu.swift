import AppKit
import LightCore
import SwiftUI

struct SessionActionsMenu: View {
    let session: SessionState
    let readOnly: Bool
    let remove: () -> Void

    var body: some View {
        let uuid = session.sessionUUID
        let disabled = readOnly && uuid == nil
        Menu {
            if let uuid {
                Button("复制会话 ID") { Self.copy(uuid, to: .general) }
                Divider()
            }
            Button("从列表移除", role: .destructive, action: remove)
                .disabled(readOnly)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(disabled ? LightTheme.textDim.opacity(0.35) : LightTheme.textDim)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(disabled)
        .accessibilityIdentifier("session-actions-" + session.key)
        .accessibilityLabel("会话更多操作")
        .help("会话更多操作")
    }

    @MainActor static func copy(_ uuid: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(uuid, forType: .string)
    }
}
