import Foundation

/// LOCAL DIAGNOSTICS (branch diag-ams-matching) — not part of the upstream release.
/// Writes "PFDIAG <key>: <message>" to stderr, which `devicectl device process launch --console`
/// streams to the Mac. A key's line is written only when its message changes, so SwiftUI
/// re-evaluating a computed property many times a second does not flood the log.
enum StudioDiag {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: [String: String] = [:]

    static func log(_ key: String, _ message: @autoclosure () -> String) {
        let text = message()
        lock.lock()
        let changed = last[key] != text
        if changed { last[key] = text }
        lock.unlock()
        guard changed else { return }
        let stamp = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
        let line = "PFDIAG \(stamp) \(key): \(text)\n"
        FileHandle.standardError.write(Data(line.utf8))
        append(line)
    }

    /// Every call is written (no change filter): protocol traces repeat lines.
    static func trace(_ key: String, _ text: String) {
        let stamp = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
        let line = "PFDIAG \(stamp) \(key): \(text)\n"
        FileHandle.standardError.write(Data(line.utf8))
        append(line)
    }

    // MARK: Rolling log file (LOCAL, PadSlice): the in-app Diagnostics log.

    /// ~1 MB current file plus one older file; the newest lines survive app exits.
    static let fileLimit = 1 << 20
    nonisolated(unsafe) private static var handle: FileHandle?
    private static let fileQueue = DispatchQueue(label: "padslice.diagnostics.log")
    static var logURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("PadSliceDiagnostics.log")
    }
    static var previousLogURL: URL { logURL.deletingPathExtension().appendingPathExtension("1.log") }

    private static func append(_ line: String) {
        let clock = Date()
        fileQueue.async {
            let manager = FileManager.default
            if handle == nil {
                if !manager.fileExists(atPath: logURL.path) { manager.createFile(atPath: logURL.path, contents: nil) }
                handle = try? FileHandle(forWritingTo: logURL)
                _ = try? handle?.seekToEnd()
                handle?.write(Data("---- PadSlice started \(clock) ----\n".utf8))
            }
            handle?.write(Data((timeFormatter.string(from: clock) + " " + line).utf8))
            if let size = try? handle?.offset(), size > UInt64(fileLimit) {
                try? handle?.close(); handle = nil
                try? manager.removeItem(at: previousLogURL)
                try? manager.moveItem(at: logURL, to: previousLogURL)
            }
        }
    }
    nonisolated(unsafe) private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"; return formatter
    }()

    /// The newest lines, oldest first (older file, then current).
    static func recentText(maxBytes: Int = 512 << 10) -> String {
        fileQueue.sync {
            try? handle?.synchronize()
            let data = [previousLogURL, logURL].compactMap { try? Data(contentsOf: $0) }.reduce(Data(), +)
            let tail = data.count > maxBytes ? data.suffix(maxBytes) : data
            return String(decoding: tail, as: UTF8.self)
        }
    }
    static func clear() {
        fileQueue.sync {
            try? handle?.close(); handle = nil
            try? FileManager.default.removeItem(at: logURL)
            try? FileManager.default.removeItem(at: previousLogURL)
        }
        lock.lock(); last = [:]; lock.unlock()
    }
}

/// LOCAL (PadSlice): Settings → Diagnostics. The switch shows technical details
/// on screens that have them (Skip objects); logging itself is always on.
enum StudioDiagnosticsPreference {
    static let key = "padslice.showDiagnostics"
}
