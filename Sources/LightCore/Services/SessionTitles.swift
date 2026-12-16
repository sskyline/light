import Foundation

public struct TitleRetry: Sendable {
    public let after: Date
    private let delay: TimeInterval

    public init(previous: TitleRetry?, now: Date) {
        delay = min((previous?.delay ?? 2.5) * 2, 60)
        after = now.addingTimeInterval(delay)
    }
}

public enum SessionTitles {
    public static func readCodexThreadTitle(
        threadId: String,
        codexHome: String = AgentConfigPaths.resolve().codexDir
    ) -> String? {
        var index = CodexTitleIndex()
        return index.read(home: codexHome)[threadId.lowercased()]
    }
}
