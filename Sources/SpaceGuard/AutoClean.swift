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

/// Permission for auto-clean to delete an item without asking. An item without a rule is never auto-cleaned,
/// however "safe" it is labelled: that label is written for a list a person reviews first.
/// Only add one when a tool recreates the whole folder by itself and it can't hold anything a person made.
struct AutoCleanRule: Codable, Sendable, Equatable {
    /// Skipped while any of these is running.
    var tools: Set<DevTool>
    /// Untouched for at least this long.
    var minAgeDays: Double? = nil
    /// Project build output: needs the "rebuildable" opt-in, and git must be ignoring the folder.
    var optIn = false
    /// Folders inside the item (relative) where the tool keeps its own git clones. Any other `.git` stops the delete.
    var toolClones: [String] = []

    static func buildOutput(_ tools: Set<DevTool>, toolClones: [String] = []) -> AutoCleanRule {
        AutoCleanRule(tools: tools, minAgeDays: 21, optIn: true, toolClones: toolClones)
    }
}

struct AutoCleanPolicy: Sendable {
    /// Also take project build output (node_modules, target/, ...) that has been idle for 21+ days.
    var includeRebuildable = false
    var safeMinAgeDays = 2.0
    var minItemBytes: Int64 = 20_000_000
    /// Never delete more than this in one run.
    var maxBytesPerRun: Int64 = 50_000_000_000
    /// Items the user has hidden.
    var ignored: Set<String> = []
    /// Items the last-moment check turned down recently, so the run can move on to the next candidate.
    var refused: Set<String> = []
    var runningTools: Set<DevTool> = []
}

/// Chooses what may be deleted without asking. Pure: no disk access beyond the path-safety check.
enum AutoClean {
    /// After a run, aim a quarter above the warning threshold so the alert doesn't return immediately.
    static func targetBytes(available: Int64, lowSpaceGB: Double) -> Int64 {
        max(0, Int64(lowSpaceGB * 1.25 * 1e9) - available)
    }

    /// Idle time this item needs, or nil when its age says nothing.
    static func requiredAgeDays(_ item: CleanItem, policy: AutoCleanPolicy) -> Double? {
        let ages = [item.autoClean?.minAgeDays, item.ageMatters ? policy.safeMinAgeDays : nil].compactMap { $0 }
        return ages.max()
    }

    static func isEligible(_ item: CleanItem, policy: AutoCleanPolicy) -> Bool {
        guard let rule = item.autoClean, item.sized, item.sureBytes >= policy.minItemBytes, !item.isIncomplete,
              !Nesting.mustKeep(item, hidden: policy.ignored), !policy.refused.contains(item.id),
              rule.tools.isDisjoint(with: policy.runningTools),
              rule.optIn ? policy.includeRebuildable : item.safety == .safe,
              case .remove(let paths) = item.action, !paths.isEmpty,
              paths.allSatisfy({ Cleaner.shared.refusal($0) == nil }) else { return false }
        guard let needed = requiredAgeDays(item, policy: policy) else { return true }
        // An unknown age is not an old one.
        guard let age = item.neverUsed ? .infinity : item.ageDays else { return false }
        return age >= needed
    }

    /// Eligible items, best candidates first, until `need` bytes are covered. Outermost items only.
    static func select(_ items: [CleanItem], containers: [String: [String]], policy: AutoCleanPolicy, need: Int64) -> [CleanItem] {
        guard need > 0 else { return [] }
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Nothing that holds a protected item, and nothing inside one.
        let kept = Set(items.filter { Nesting.mustKeep($0, hidden: policy.ignored) }.map(\.id))
        let holdsKept = Set(kept.flatMap { containers[$0] ?? [] })
        let candidates = items.filter {
            isEligible($0, policy: policy) && !holdsKept.contains($0.id) && kept.isDisjoint(with: containers[$0.id] ?? [])
        }
        var chosen: [String] = []
        for item in candidates.sorted(by: { $0.priority > $1.priority }) {
            if Nesting.bytes(Set(chosen), items: byID, containers: containers, counting: \.sureBytes) >= need { break }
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
/// Titles name the Mac (its short host name, like "macmini") so alerts from several Macs can be told apart.
enum Alerts {
    /// " on macmini", or nothing when there is no name.
    private static func on(_ device: String) -> String {
        let name = device.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "" : " on \(name)"
    }

    static func lowSpace(level: DiskLevel, available: Int64, recommended: Int64, device: String = Device.name) -> Alert {
        let critical = level == .critical
        return Alert(
            title: (critical ? "Disk almost full" : "Disk space low") + "\(on(device)): \(Fmt.bytes(available)) left",
            body: recommended > 0
                ? "SpaceGuard found \(Fmt.bytes(recommended)) of stale dev caches that are safe to clean. Click to review."
                : "Click to see which dev caches are taking space.",
            priority: critical ? 5 : 4,
            tags: [critical ? "rotating_light" : "warning"])
    }

    static func preview(items: [CleanItem], freed: Int64, available: Int64, device: String = Device.name) -> Alert {
        Alert(title: "Would free \(Fmt.bytes(freed))\(on(device)) (\(Fmt.bytes(available)) left)",
              body: "Auto-clean is in preview mode, so nothing was deleted. Found: \(summary(items)). Set Auto-clean to Automatic in SpaceGuard settings to delete these.",
              priority: 3, tags: ["eyes"])
    }

    /// `items` are the ones actually removed.
    static func cleaned(items: [CleanItem], freed: Int64, failures: Int, device: String = Device.name) -> Alert {
        Alert(title: "Freed about \(Fmt.bytes(freed))\(on(device))",
              body: "Auto-clean removed: \(summary(items))." + (failures > 0 ? " \(failures) failed." : ""),
              priority: 3, tags: [failures > 0 ? "warning" : "broom"])
    }

    /// Sent by the Send Test button in Settings.
    static func test(device: String = Device.name) -> Alert {
        let name = device.trimmingCharacters(in: .whitespacesAndNewlines)
        return Alert(title: name.isEmpty ? "SpaceGuard test" : "SpaceGuard test from \(name)",
                     body: "Alerts from this Mac will arrive here.", priority: 3, tags: ["white_check_mark"])
    }

    /// "Xcode 8.1 GB, Node 4.2 GB" (three largest categories).
    private static func summary(_ items: [CleanItem]) -> String {
        var sums: [Category: Int64] = [:]
        for i in items { sums[i.category, default: 0] += i.sureBytes }
        let top = sums.sorted { $0.value > $1.value }
        var parts = top.prefix(3).map { "\($0.key.label) \(Fmt.bytes($0.value))" }
        if top.count > 3 { parts.append("+\(top.count - 3) more") }
        return parts.joined(separator: ", ")
    }
}
