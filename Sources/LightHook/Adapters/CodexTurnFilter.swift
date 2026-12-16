import CryptoKit
import Foundation
import LightEvents

enum CodexTurnFilter {
    // Keep the existing marker filenames so a hook update can finish filtering in-flight turns.
    private static let backgroundTurnMarkerPrefix = "light-codex-suggestion-"
    private static let backgroundTurnMarkerTTL: TimeInterval = 24 * 60 * 60
    private static let suggestionPromptPrefix = "This is an app-generated request for a suggested next user message. The user did not write this message."
    private static let orcaPredictionPromptPrefix =
        "Do not call any tools and do not continue the task. " +
        "Write the message the user is most likely to send you next, worded the way they write to you:"
    private static let orcaBranchNamePromptPrefixes = ["the coding task", "the code changes"].map { subject in
        "Generate a short git branch name that summarizes \(subject) described below.\n" +
        "Output ONLY the branch name on a single line, nothing else.\n"
    }

    private static func pruneStaleBackgroundTurnMarkers() {
        let dir = HookLog.directory
        let fm = FileManager.default
        let now = Date()
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for name in entries where name.hasPrefix(backgroundTurnMarkerPrefix) {
            let suffix = name.dropFirst(backgroundTurnMarkerPrefix.count)
            guard suffix.count == 64, suffix.allSatisfy(\.isHexDigit) else { continue }
            let full = (dir as NSString).appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: full),
               let type = attrs[.type] as? FileAttributeType, type == .typeRegular,
               let mtime = attrs[.modificationDate] as? Date,
               now.timeIntervalSince(mtime) > backgroundTurnMarkerTTL {
                try? fm.removeItem(atPath: full)
            }
        }
    }

    private static func isCodexBackgroundPrompt(_ prompt: String?, transcriptPath: String?) -> Bool {
        guard let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        if prompt.hasPrefix(suggestionPromptPrefix) { return true }
        // A missing transcript alone is insufficient to classify a user turn as a background task.
        guard (transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty else { return false }
        return prompt.hasPrefix(orcaPredictionPromptPrefix) || orcaBranchNamePromptPrefixes.contains(where: prompt.hasPrefix)
    }

    static func shouldIgnore(type: EventType, prompt: String?, transcriptPath: String?, sessionId: String?) -> Bool {
        let isBackground = type == .userPrompt && isCodexBackgroundPrompt(prompt, transcriptPath: transcriptPath)
        guard let sessionId, !sessionId.isEmpty else { return isBackground }

        let digest = SHA256.hash(data: Data(sessionId.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let marker = (HookLog.directory as NSString).appendingPathComponent("\(backgroundTurnMarkerPrefix)\(hex)")
        let fm = FileManager.default

        if type == .userPrompt {
            if isBackground {
                fm.createFile(atPath: marker, contents: Data(), attributes: [.posixPermissions: 0o600])
                pruneStaleBackgroundTurnMarkers()
            } else {
                try? fm.removeItem(atPath: marker)
            }
            return isBackground
        }

        var ignored = false
        if let attrs = try? fm.attributesOfItem(atPath: marker),
           let mtime = attrs[.modificationDate] as? Date {
            if Date().timeIntervalSince(mtime) <= backgroundTurnMarkerTTL {
                ignored = true
            } else {
                try? fm.removeItem(atPath: marker)
            }
        }
        if type == .stop || type == .interrupt || type == .sessionEnd {
            try? fm.removeItem(atPath: marker)
        }
        return ignored
    }
}
