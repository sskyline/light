import Foundation

public enum ISO8601Date {
    private static let lock = NSLock()
    private static let seconds = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let localTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private static let zhDateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy/M/d HH:mm:ss"
        return f
    }()

    public static func nowString() -> String {
        string(from: Date())
    }

    public static func string(from date: Date) -> String {
        fractional.format(date)
    }

    public static func parse(_ raw: String) -> Date? {
        // Immutable format styles let the store, metadata service and view labels parse concurrently.
        let style = raw.utf8.contains(UInt8(ascii: ".")) ? fractional : seconds
        return try? style.parse(raw)
    }

    public static func formatClockTime(_ raw: String) -> String {
        guard let date = parse(raw) else { return "" }
        lock.lock()
        defer { lock.unlock() }
        return localTimeFormatter.string(from: date)
    }

    public static func formatZhDateTime(_ date: Date = Date()) -> String {
        lock.lock()
        defer { lock.unlock() }
        return zhDateTimeFormatter.string(from: date)
    }
}
