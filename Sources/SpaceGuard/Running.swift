import AppKit
import Foundation

/// Spots caches whose app or tool is open right now. They stay listed, but aren't preselected.
enum Running {
    struct App: Equatable, Sendable {
        var bundleID: String
        var names: [String]
    }

    static func apps() -> [App] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard let id = app.bundleIdentifier else { return nil }
            let file = app.bundleURL?.deletingPathExtension().lastPathComponent
            return App(bundleID: id, names: [app.localizedName, file].compactMap { $0 })
        }
    }

    /// Item id → the app or tool using it.
    static func owners(_ items: [CleanItem], apps: [App], tools: Set<DevTool>) -> [String: String] {
        var out: [String: String] = [:]
        for item in items {
            if let rule = item.autoClean, !rule.optIn, let tool = rule.tools.intersection(tools).map(\.rawValue).min() {
                out[item.id] = tool
            } else if let app = apps.first(where: { app in item.paths.contains { uses($0, app) } }) {
                out[item.id] = app.names.first ?? app.bundleID
            }
        }
        return out
    }

    /// Whether `path` is (in) an app's folder in ~/Library/Caches, ~/Library/Application Support or ~/Library/Logs.
    private static func uses(_ path: String, _ app: App) -> Bool {
        for parent in ["/Library/Caches/", "/Library/Application Support/", "/Library/Logs/"] {
            guard let r = path.range(of: parent) else { continue }
            let folders = path[r.upperBound...].split(separator: "/").prefix(2).map { $0.lowercased() }
            guard let top = folders.first else { return false }
            let id = app.bundleID.lowercased()
            if top == id || top.hasPrefix(id + ".") { return true }
            for name in app.names.map({ $0.lowercased() }) where !name.isEmpty {
                // "Google" holds "Google Chrome"'s cache.
                if folders.count == 1, name.hasPrefix(top + " ") { return true }
                // "IntelliJIdea2024.3" belongs to "IntelliJ IDEA".
                let squeezed = name.replacingOccurrences(of: " ", with: "")
                if folders.contains(where: { $0 == name || (squeezed.count > 4 && $0.hasPrefix(squeezed)) }) { return true }
            }
        }
        return false
    }
}

/// Local Time Machine snapshots keep deleted files on disk until macOS drops the snapshot. Only ever counted.
enum Snapshots {
    static func count(in tmutil: String) -> Int {
        tmutil.split(separator: "\n").filter { $0.contains("com.apple.TimeMachine.") }.count
    }

    static func count() -> Int {
        let r = Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], timeout: 20)
        return r.ok ? count(in: r.out) : 0
    }
}
