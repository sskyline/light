import Foundation

/// Read once and retain the exact bytes so a later write can detect an intervening edit.
/// Resolve the final destination before replacing a file to preserve user-managed symlinks.
struct HookConfigurationFile {
    private let source: URL
    private let target: URL
    private var original: Data?
    private(set) var config: [String: Any] = [:]
    private(set) var error: String?

    init(at path: String) {
        source = URL(fileURLWithPath: path)
        target = source.resolvingSymlinksInPath()
        do {
            let data = try Data(contentsOf: source)
            original = data
            guard let text = String(data: data, encoding: .utf8) else {
                error = "配置文件无法按 UTF-8 读取"
                return
            }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                error = "配置文件顶层需要 JSON 对象"
                return
            }
            config = fields
        } catch CocoaError.fileReadNoSuchFile {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil {
                error = "配置符号链接的目标无法读取"
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func save(_ fields: [String: Any], result: inout HookTargetResult) {
        guard result.added > 0 || result.updated > 0 else { return }
        guard error == nil else { result.error = error; return }
        do {
            var data = try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            data.append(0x0A)
            let fm = FileManager.default
            guard source.resolvingSymlinksInPath() == target, unchanged() else {
                result.error = "配置文件已被其他程序修改，请刷新后重试。"
                return
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if original != nil {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                let backup = "\(target.path).light-backup-\(formatter.string(from: Date()))-\(UUID().uuidString)"
                try fm.copyItem(atPath: target.path, toPath: backup)
                result.backupPath = backup
            }
            try data.write(to: target, options: .atomic)
            result.changed = true
        } catch {
            result.error = error.localizedDescription
        }
    }

    private func unchanged() -> Bool {
        if let original { return (try? Data(contentsOf: target)) == original }
        let fm = FileManager.default
        return !fm.fileExists(atPath: source.path) && (try? fm.destinationOfSymbolicLink(atPath: source.path)) == nil
    }
}
