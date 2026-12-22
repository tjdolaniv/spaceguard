import Foundation

enum AutoCleanMode: String, CaseIterable, Sendable {
    /// Do nothing.
    case off
    /// Say what would be cleaned, without deleting anything.
    case preview
    /// Delete, and say what was deleted.
    case automatic

    var label: String {
        switch self {
        case .off: return "Off"
        case .preview: return "Preview only"
        case .automatic: return "Automatic"
        }
    }
}

struct AutoCleanPolicy: Sendable {
    /// Also take `rebuildable` items (node_modules, build outputs) that have been idle for `rebuildableMinAgeDays`.
    var includeRebuildable = false
    var rebuildableMinAgeDays = 21.0
    var safeMinAgeDays = 2.0
    var minItemBytes: Int64 = 20_000_000
    /// Never delete more than this in one run.
    var maxBytesPerRun: Int64 = 50_000_000_000
    var ignored: Set<String> = []
    /// Categories whose owning tool is running right now (e.g. Xcode), so their caches are in use.
    var busyCategories: Set<Category> = []
}

/// Chooses what may be deleted without asking. Pure: no disk access beyond the path-safety check.
enum AutoClean {
    /// After a run, aim a quarter above the warning threshold so the alert doesn't return immediately.
    static func targetBytes(available: Int64, lowSpaceGB: Double) -> Int64 {
        max(0, Int64(lowSpaceGB * 1.25 * 1e9) - available)
    }

    static func isEligible(_ item: CleanItem, policy: AutoCleanPolicy) -> Bool {
        guard item.sized, item.bytes >= policy.minItemBytes, item.warning == nil, !item.inUse,
              !policy.ignored.contains(item.id), !policy.busyCategories.contains(item.category),
              case .remove(let paths) = item.action, !paths.isEmpty,
              paths.allSatisfy({ Cleaner.shared.refusal($0) == nil }) else { return false }
        switch item.safety {
        case .safe: return !item.ageMatters || item.effectiveAge >= policy.safeMinAgeDays
        case .rebuildable: return policy.includeRebuildable && item.effectiveAge >= policy.rebuildableMinAgeDays
        case .caution: return false
        }
    }

    /// Eligible items, best candidates first, until `need` bytes are covered. Outermost items only.
    static func select(_ items: [CleanItem], containers: [String: [String]], policy: AutoCleanPolicy, need: Int64) -> [CleanItem] {
        guard need > 0 else { return [] }
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var chosen: [String] = []
        for item in items.filter({ isEligible($0, policy: policy) }).sorted(by: { $0.priority > $1.priority }) {
            if Nesting.bytes(Set(chosen), items: byID, containers: containers) >= need { break }
            let trial = Set(chosen + [item.id])
            if Nesting.bytes(trial, items: byID, containers: containers) > policy.maxBytesPerRun { continue }
            chosen.append(item.id)
        }
        let set = Set(chosen)
        return chosen.compactMap { byID[$0] }.filter { !(containers[$0.id]?.contains(where: set.contains) ?? false) }
    }
}

/// One line per decision, in ~/Library/Logs/SpaceGuard, so deletions can always be traced.
enum AuditLog {
    static let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/SpaceGuard/auto-clean.log")

    static func append(_ lines: [String], to url: URL = AuditLog.url, now: Date = Date()) {
        let stamp = ISO8601DateFormatter().string(from: now)
        let text = lines.map { "\(stamp) \($0)\n" }.joined()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = text.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

/// Alert wording, shared by the macOS banner and ntfy. Never includes paths or project names.
enum Alerts {
    static func lowSpace(level: DiskLevel, available: Int64, recommended: Int64) -> Alert {
        let critical = level == .critical
        return Alert(
            title: critical ? "Disk almost full: \(Fmt.bytes(available)) left" : "Disk space low: \(Fmt.bytes(available)) left",
            body: recommended > 0
                ? "SpaceGuard found \(Fmt.bytes(recommended)) of stale dev caches that are safe to clean. Click to review."
                : "Click to see which dev caches are taking space.",
            priority: critical ? 5 : 4,
            tags: [critical ? "rotating_light" : "warning"])
    }

    static func preview(items: [CleanItem], freed: Int64, available: Int64) -> Alert {
        Alert(title: "Would free \(Fmt.bytes(freed)) (\(Fmt.bytes(available)) left)",
              body: "Auto-clean is in preview mode, so nothing was deleted. Found: \(summary(items)). Set Auto-clean to Automatic in SpaceGuard settings to delete these.",
              priority: 3, tags: ["eyes"])
    }

    static func cleaned(items: [CleanItem], freed: Int64, failures: Int) -> Alert {
        Alert(title: "Freed about \(Fmt.bytes(freed))",
              body: "Auto-clean removed: \(summary(items))." + (failures > 0 ? " \(failures) failed." : ""),
              priority: 3, tags: [failures > 0 ? "warning" : "broom"])
    }

    /// "Xcode 8.1 GB, Node 4.2 GB" (three largest categories).
    private static func summary(_ items: [CleanItem]) -> String {
        var sums: [Category: Int64] = [:]
        for i in items { sums[i.category, default: 0] += i.bytes }
        let top = sums.sorted { $0.value > $1.value }
        var parts = top.prefix(3).map { "\($0.key.label) \(Fmt.bytes($0.value))" }
        if top.count > 3 { parts.append("+\(top.count - 3) more") }
        return parts.joined(separator: ", ")
    }
}
