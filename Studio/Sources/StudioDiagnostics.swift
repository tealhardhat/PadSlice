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
        FileHandle.standardError.write(Data("PFDIAG \(stamp) \(key): \(text)\n".utf8))
    }
}
